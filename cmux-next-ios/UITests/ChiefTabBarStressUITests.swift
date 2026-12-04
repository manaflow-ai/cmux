import XCTest

/// Exploration for Aziz's "after returning from a chief conversation the tab bar disappears"
/// (2026-12-04): the ways back that `ChiefTabBarReturnUITests` does not take. A Back tapped or an
/// edge swipe started while the push still runs, a double tap on the row, a send and Back while
/// Chief answers (his photo shows Chief typing on the row), Chief's streaming reply on screen, the
/// Mac's Home list rows, and the app sent away while the conversation is up. Each step prints a
/// `CMUX_CHIEF_TABBAR` line with the probe's state (`nav=` screens on Home's navigation controller,
/// `path=` the shell's path for it).
final class ChiefTabBarStressUITests: XCTestCase {
    private static let settle: TimeInterval = 15

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testBackAndSwipeWhileThePushRuns() {
        let app = launch()
        for round in 1...3 {
            chiefRow(app).tap()
            let back = app.buttons["Back"].firstMatch
            _ = back.waitForExistence(timeout: 5)
            back.tap()
            expectRoot(app, "r\(round)-back-during-push")
            chiefRow(app).tap()
            edgeSwipe(app, commit: true)
            settleOn(app, "r\(round)-swipe-during-push")
        }
    }

    @MainActor
    func testDoubleTapOnTheRow() {
        let app = launch()
        for round in 1...2 {
            chiefRow(app).doubleTap()
            settleOn(app, "r\(round)-double-tap-open")
            for _ in 0..<3 where composer(app).waitForExistence(timeout: 3) {
                tapBack(app)
            }
            expectRoot(app, "r\(round)-double-tap-back")
        }
    }

    @MainActor
    func testSendThenLeaveWhileChiefAnswers() {
        let app = launch()
        for (round, wait) in [0.3, 1.2, 2.5, 4.0].enumerated() {
            open(app, "r\(round)-open")
            send(app, "status? \(round)")
            Thread.sleep(forTimeInterval: wait)
            if round % 2 == 0 { tapBack(app) } else { edgeSwipe(app, commit: true) }
            expectRoot(app, "r\(round)-left-after-\(wait)s")
        }
    }

    @MainActor
    func testStreamingReplyOnScreen() {
        let app = launch(extra: ["-cmux-mobile-chief-live"])
        for round in 1...2 {
            open(app, "r\(round)-open-streaming")
            Thread.sleep(forTimeInterval: 1.5)
            tapBack(app)
            expectRoot(app, "r\(round)-back-streaming")
            open(app, "r\(round)-open-streaming-2")
            Thread.sleep(forTimeInterval: 1.5)
            edgeSwipe(app, commit: true)
            expectRoot(app, "r\(round)-swipe-streaming")
        }
    }

    @MainActor
    func testMacHomeListRow() {
        let app = launch(extra: ["-cmux-mobile-demo", "chief-list"])
        for round in 1...2 {
            open(app, "r\(round)-open-list-row")
            tapBack(app)
            expectRoot(app, "r\(round)-back-list-row")
            open(app, "r\(round)-open-list-row-2")
            edgeSwipe(app, commit: true)
            expectRoot(app, "r\(round)-swipe-list-row")
        }
    }

    /// Home's compose: New Message to the Mac's Chief, a send there closes the sheet and pushes the
    /// conversation in the same moment.
    @MainActor
    func testNewMessageToChiefThenBack() {
        let app = launch(extra: ["-cmux-mobile-demo", "new-message"])
        for round in 1...2 {
            let compose = app.buttons["home.compose"]
            XCTAssertTrue(compose.waitForExistence(timeout: 15), "compose")
            compose.tap()
            let to = app.textFields["conversation.compose.to"]
            XCTAssertTrue(to.waitForExistence(timeout: 10), "New Message")
            let chief = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.compose.suggestion.chief:mac'")).firstMatch
            if !chief.waitForExistence(timeout: 5) { to.typeText("Chief") }
            XCTAssertTrue(chief.waitForExistence(timeout: 5), "the Mac's Chief in New Message")
            chief.tap()
            let field = app.textViews["conversation.composer.text"].firstMatch
            if field.waitForExistence(timeout: 5) {
                field.tap()
                field.typeText("hello \(round)")
            }
            let send = app.buttons["conversation.composer.send"].firstMatch
            if send.waitForExistence(timeout: 5), send.isHittable { send.tap() }
            settleOn(app, "r\(round)-new-message-sent")
            if composer(app).exists { tapBack(app) }
            expectRoot(app, "r\(round)-new-message-back")
        }
    }

    @MainActor
    func testAwayAndBackWhileUp() {
        let app = launch()
        for round in 1...2 {
            open(app, "r\(round)-open")
            XCUIDevice.shared.press(.home)
            _ = app.wait(for: .runningBackground, timeout: 10)
            app.activate()
            _ = app.wait(for: .runningForeground, timeout: 10)
            settleOn(app, "r\(round)-foreground")
            tapBack(app)
            expectRoot(app, "r\(round)-back-after-foreground")
        }
    }

    // MARK: Steps

    @MainActor
    private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "home", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe"] + extra
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "no tab bar at launch")
        return app
    }

    @MainActor
    private func chiefRow(_ app: XCUIApplication) -> XCUIElement {
        let any = app.descendants(matching: .any)
        for id in ["home.chief.mac", "home.chief"] where any[id].firstMatch.waitForExistence(timeout: 5) {
            return any[id].firstMatch
        }
        return any.matching(NSPredicate(format: "identifier BEGINSWITH 'home.row.'")).firstMatch
    }

    @MainActor
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.textViews["conversation.composer.text"].firstMatch
    }

    @MainActor
    private func open(_ app: XCUIApplication, _ step: String) {
        let row = chiefRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(step): no Chief row")
        row.tap()
        XCTAssertTrue(composer(app).waitForExistence(timeout: 15), "\(step): no conversation")
        log(app, step)
    }

    @MainActor
    private func send(_ app: XCUIApplication, _ text: String) {
        let field = composer(app)
        field.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else { return }
        field.typeText(text)
        let send = app.buttons["conversation.composer.send"].firstMatch
        if send.waitForExistence(timeout: 3), send.isHittable { send.tap() }
    }

    @MainActor
    private func tapBack(_ app: XCUIApplication) {
        let back = app.buttons["Back"].firstMatch
        if back.waitForExistence(timeout: 10) { back.tap() } else { XCTFail("no Back") }
    }

    @MainActor
    private func edgeSwipe(_ app: XCUIApplication, commit: Bool) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: commit ? 0.9 : 0.25, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: commit ? .fast : .slow, thenHoldForDuration: commit ? 0 : 0.4)
    }

    // MARK: Checks

    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["shell.tabbar.probe"].firstMatch
    }

    /// Whatever the step left on screen: the root (bar drawn, stacks at 0) or the conversation
    /// (bar gone, stacks at 1). Never the root without the bar, or a stack and a path that disagree.
    @MainActor
    private func settleOn(_ app: XCUIApplication, _ step: String) {
        Thread.sleep(forTimeInterval: 1.5)
        if composer(app).exists {
            log(app, step + " (conversation)")
            let state = (probe(app).value as? String) ?? ""
            XCTAssertTrue(state.hasPrefix("gone"), "\(step): bar drawn over the conversation [\(state)]")
        } else {
            expectRoot(app, step)
        }
    }

    @MainActor
    private func expectRoot(_ app: XCUIApplication, _ step: String) {
        let probe = probe(app)
        let pattern = "^drawn .* ax=1 touch=1 .* nav=1 path=0$"
        let ok = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "value MATCHES %@", pattern), evaluatedWith: probe)],
                                  timeout: Self.settle) == .completed
            || ((probe.value as? String)?.range(of: pattern, options: .regularExpression)) != nil
        let state = (probe.value as? String) ?? "no probe"
        print("CMUX_CHIEF_TABBAR \(step) root: \(ok ? "ok" : "NO TAB BAR") [\(state)]")
        XCTAssertTrue(ok, "\(step): Home's list without a working tab bar [\(state)]")
        attach(app, ok ? step : "FAIL-\(step)")
    }

    @MainActor
    private func log(_ app: XCUIApplication, _ step: String) {
        print("CMUX_CHIEF_TABBAR \(step): [\((probe(app).value as? String) ?? "no probe")]")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
