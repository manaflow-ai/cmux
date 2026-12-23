import XCTest

/// Aziz, 2026-12-06: Mail's and Conductor's toolbars morph from one screen into the next on a push.
/// The Chief conversation now keeps the system navigation bar (its Teams or Back, and its "…"), so
/// UIKit morphs the root's bar items into a pushed conversation's and back on the pop.
///
/// Root -> "…" -> Conversations -> Design (pushed) -> Back -> root, in dark and light; a frame at each
/// step, mid-push and mid-pop too. Each check prints a `CMUX_CHIEF_MORPH` line.
final class ChiefPushToolbarMorphUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testChiefPushMorphsTheNavigationBarDark() { walk("dark") }

    @MainActor
    func testChiefPushMorphsTheNavigationBarLight() { walk("light") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let teams = app.buttons["chief.teams"].firstMatch
        XCTAssertTrue(teams.waitForExistence(timeout: 30), "\(look): Teams\n\(app.debugDescription)")
        let rootBar = app.navigationBars.firstMatch
        print("CMUX_CHIEF_MORPH \(look) root: bar=\(rootBar.exists) teamsInBar=\(rootBar.buttons["chief.teams"].exists)")
        XCTAssertTrue(rootBar.buttons["chief.teams"].exists, "\(look): Teams is not a navigation bar item")
        pause(2)
        attach(app, "\(look)-1-root")

        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "\(look): the … button\n\(app.debugDescription)")
        XCTAssertTrue(more.isHittable, "\(look): the … button takes no tap")
        more.tap()
        let conversations = app.buttons["Conversations"].firstMatch
        XCTAssertTrue(conversations.waitForExistence(timeout: 5), "\(look): the menu's Conversations\n\(app.debugDescription)")
        conversations.tap()
        let design = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Design")).firstMatch
        XCTAssertTrue(design.waitForExistence(timeout: 5), "\(look): Design\n\(app.debugDescription)")
        design.tap()
        // Mid-push: the bar's items on their way from the root's to the pushed conversation's.
        attach(app, "\(look)-2-push")
        let designHeader = app.buttons.matching(identifier: "conversation.header.name")
            .matching(NSPredicate(format: "label == %@", "Design")).firstMatch
        let loading = app.descendants(matching: .any)["home.conversation.loading"].firstMatch
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in designHeader.exists || loading.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed, "\(look): Design opens\n\(app.debugDescription)")
        pause(2)
        let back = app.navigationBars.buttons.element(boundBy: 0)
        print("CMUX_CHIEF_MORPH \(look) pushed: back=\(back.exists ? back.identifier + "/" + back.label : "none") teams=\(app.buttons["chief.teams"].exists)")
        XCTAssertTrue(back.exists && back.isHittable, "\(look): no system Back on the pushed conversation\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["chief.teams"].exists, "\(look): Teams is still up over the pushed conversation")
        attach(app, "\(look)-3-pushed")

        back.tap()
        attach(app, "\(look)-4-pop")
        XCTAssertTrue(teams.waitForExistence(timeout: 10), "\(look): Back did not reach the root\n\(app.debugDescription)")
        pause(1)
        print("CMUX_CHIEF_MORPH \(look) back: root=\(teams.exists)")
        attach(app, "\(look)-5-root-again")
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.chief.aiSharingConsent", "YES", "-cmux-mobile-demo", "new-message-mac-only"]
        app.launchArguments += TeamSwitcherLaunch.drawer
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
