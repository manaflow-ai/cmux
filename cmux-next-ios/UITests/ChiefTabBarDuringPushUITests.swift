import ObjectiveC.runtime
import XCTest

/// Aziz, 2026-12-04, from his iPhone: "after returning from a chief conversation the tab bar
/// disappears" (Home's Chief list, no bar under it). A finger is faster than XCTest: it can swipe
/// back, or tap the header's Back, while the conversation is still sliding in. XCTest waits for
/// the app to go idle (animations included) before every event, so a plain UI test never does
/// that; these tests turn the wait off for the fast part (``Quiescence``), tap the Chief row and
/// leave after a short delay, then check where the stack landed: the conversation with no bar,
/// or Home's list with the bar drawn and the shell's path, the navigation controller and the
/// screen agreeing (the probe's `nav=1 path=0`).
final class ChiefTabBarDuringPushUITests: XCTestCase {
    /// How long after the row tap the swipe or Back comes (the push runs about 0.5 s).
    private static let delays: [TimeInterval] = [0.05, 0.15, 0.25, 0.35, 0.5]

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        Quiescence.restore()
        super.tearDown()
    }

    @MainActor
    func testEdgeSwipeWhileTheConversationSlidesIn() {
        let app = launch()
        for delay in Self.delays {
            let row = chiefRow(app)
            Quiescence.skip()
            let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.tap()
            Thread.sleep(forTimeInterval: delay)
            edgeSwipe(app)
            Quiescence.restore()
            settle(app, "swipe-after-\(delay)s")
        }
    }

    @MainActor
    func testBackWhileTheConversationSlidesIn() {
        let app = launch()
        // Where the header's Back sits, from one open that settles.
        let row = chiefRow(app)
        row.tap()
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 15), "no Back in the conversation header")
        let backPoint = back.frame
        back.tap()
        expectRoot(app, "first-open-back")
        for delay in Self.delays {
            let row = chiefRow(app)
            Quiescence.skip()
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            Thread.sleep(forTimeInterval: delay)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: backPoint.midX, dy: backPoint.midY)).tap()
            Quiescence.restore()
            settle(app, "back-after-\(delay)s")
        }
    }

    /// The same leaves with every animation ten times slower in this launch
    /// (`-cmux-mobile-animation-speed 0.1`, the windows' layer speed): the push runs for
    /// seconds, so the swipe and the Back surely land inside it, whatever the host's speed.
    @MainActor
    func testSwipeAndBackInsideASlowPush() {
        let app = launch(animationSpeed: 0.1)
        let row = chiefRow(app)
        row.tap()
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 30), "no Back in the conversation header")
        Thread.sleep(forTimeInterval: 6)
        let backPoint = back.frame
        back.tap()
        Thread.sleep(forTimeInterval: 6)
        expectRoot(app, "slow-first-open-back")
        for delay in Self.slowDelays {
            for leave in ["swipe", "back"] {
                let row = chiefRow(app)
                Quiescence.skip()
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                Thread.sleep(forTimeInterval: delay)
                attach(app, "slow-\(leave)-after-\(delay)s-mid-push")
                if leave == "swipe" {
                    edgeSwipe(app)
                } else {
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: backPoint.midX, dy: backPoint.midY)).tap()
                }
                Thread.sleep(forTimeInterval: 0.3)
                attach(app, "slow-\(leave)-after-\(delay)s-left")
                Quiescence.restore()
                // The slowed pop or push ends: ten times its half second, and some.
                Thread.sleep(forTimeInterval: 8)
                settle(app, "slow-\(leave)-after-\(delay)s", wait: 8)
            }
        }
    }

    /// Seconds into the slow push (about five seconds long) when the swipe or Back comes.
    private static let slowDelays: [TimeInterval] = [0.6, 1.5, 3.0]

    // MARK: Steps

    @MainActor
    private func launch(animationSpeed: Double? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "home", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe"]
        if let animationSpeed { app.launchArguments += ["-cmux-mobile-animation-speed", String(animationSpeed)] }
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "no tab bar at launch")
        print("CMUX_CHIEF_TABBAR quiescence wait can be skipped: \(Quiescence.available)")
        return app
    }

    @MainActor
    private func chiefRow(_ app: XCUIApplication) -> XCUIElement {
        let any = app.descendants(matching: .any)
        for id in ["home.chief.mac", "home.chief"] where any[id].firstMatch.waitForExistence(timeout: 10) {
            return any[id].firstMatch
        }
        return any.matching(NSPredicate(format: "identifier BEGINSWITH 'home.row.'")).firstMatch
    }

    @MainActor
    private func edgeSwipe(_ app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    // MARK: Checks

    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["shell.tabbar.probe"].firstMatch
    }

    /// Wherever the fast leave landed: the conversation (bar gone; then Back must bring Home's
    /// list with the bar) or Home's list with a working bar. Never Home's list without it.
    @MainActor
    private func settle(_ app: XCUIApplication, _ step: String, wait: TimeInterval = 2) {
        Thread.sleep(forTimeInterval: wait)
        let state = (probe(app).value as? String) ?? "no probe"
        let composer = app.textViews["conversation.composer.text"].firstMatch
        if composer.exists {
            print("CMUX_CHIEF_TABBAR \(step): conversation [\(state)]")
            XCTAssertTrue(state.hasPrefix("gone"), "\(step): the bar is drawn over the conversation [\(state)]")
            attach(app, "\(step)-conversation")
            let back = app.buttons["Back"].firstMatch
            if back.waitForExistence(timeout: 5) { back.tap() }
            Thread.sleep(forTimeInterval: wait)
        }
        expectRoot(app, step)
    }

    @MainActor
    private func expectRoot(_ app: XCUIApplication, _ step: String) {
        let probe = probe(app)
        let pattern = "^drawn .* ax=1 touch=1 .* nav=1 path=0$"
        let ok = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "value MATCHES %@", pattern), evaluatedWith: probe)],
                                  timeout: 15) == .completed
            || ((probe.value as? String)?.range(of: pattern, options: .regularExpression)) != nil
        let workspaces = app.tabBars.buttons["Workspaces"]
        let hittable = workspaces.waitForExistence(timeout: 5) && workspaces.isHittable
        let state = (probe.value as? String) ?? "no probe"
        print("CMUX_CHIEF_TABBAR \(step) root: \(ok && hittable ? "ok" : "NO TAB BAR") [\(state)]")
        XCTAssertTrue(ok, "\(step): Home's list without the tab bar, or a stack and path that disagree [\(state)]")
        XCTAssertTrue(hittable, "\(step): the Workspaces tab button is not hittable [\(state)]")
        attach(app, ok && hittable ? step : "FAIL-\(step)")
        if hittable {
            workspaces.tap()
            XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 10), "\(step): Workspaces did not show its list")
            app.tabBars.buttons["Home"].tap()
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

/// XCTest's wait for the app to go idle before and after each event (`XCUIApplicationProcess`),
/// skipped while a test needs an event inside an animation, then put back.
enum Quiescence {
    private static let names = ["waitForQuiescenceIncludingAnimationsIdle:", "waitForQuiescenceIncludingAnimationsIdle:isPreEvent:"]
    nonisolated(unsafe) private static var originals: [String: IMP] = [:]

    private static func method(_ name: String) -> Method? {
        guard let process = NSClassFromString("XCUIApplicationProcess") else { return nil }
        return class_getInstanceMethod(process, NSSelectorFromString(name))
    }

    static var available: Bool { names.contains { method($0) != nil } }

    static func skip() {
        for name in names {
            guard originals[name] == nil, let method = method(name) else { continue }
            let skip: IMP
            if name.hasSuffix("isPreEvent:") {
                let block: @convention(block) (AnyObject, Bool, Bool) -> Void = { _, _, _ in }
                skip = imp_implementationWithBlock(block)
            } else {
                let block: @convention(block) (AnyObject, Bool) -> Void = { _, _ in }
                skip = imp_implementationWithBlock(block)
            }
            originals[name] = method_setImplementation(method, skip)
        }
    }

    static func restore() {
        for (name, original) in originals {
            if let method = method(name) { method_setImplementation(method, original) }
        }
        originals = [:]
    }
}
