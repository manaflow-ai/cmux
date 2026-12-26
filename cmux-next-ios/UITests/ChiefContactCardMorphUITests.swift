import XCTest

/// Aziz, 2026-12-09: "do the same transition for when we navigate to chief's contact card that has the
/// mode picker". The Chief conversation's Teams (or Back) and "…" are the system navigation bar's
/// items, and Chief's info page (``ChiefSettingsView``: the avatar, the quick actions, the engine card
/// with Harness, Model and Effort) shows the system bar too, with its Back and Edit; so UIKit morphs
/// the conversation's bar items into the page's on the push and back on the pop.
///
/// Root -> name -> info -> Back -> root, then a pushed conversation -> name -> info -> Back, in dark and
/// light; a frame at each step, mid-push and mid-pop too. The readings go in the frames' names (the
/// run keeps attachments, not the test's prints).
final class ChiefContactCardMorphUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testChiefContactCardMorphsTheNavigationBarDark() { walk("dark") }

    @MainActor
    func testChiefContactCardMorphsTheNavigationBarLight() { walk("light") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let teams = app.buttons["chief.teams"].firstMatch
        XCTAssertTrue(teams.waitForExistence(timeout: 30), "\(look): Teams\n\(app.debugDescription)")
        pause(2)
        attach(app, "\(look)-root-1-conversation")

        // From the Chief root: Teams and "…" morph into the info page's Back and Edit, and back on a
        // tap of Back: the bar's items stay the card's as the pop begins (Aziz, 2026-12-09: the
        // root's ☰ and … were on the bar at once and the pop ran in about 3 frames).
        let name = app.buttons["conversation.header.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10), "\(look): the header's name\n\(app.debugDescription)")
        name.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chief.settings"].firstMatch.waitForExistence(timeout: 10),
                      "\(look): Chief's info page\n\(app.debugDescription)")
        pause(1.5)
        let tapBack = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(tapBack.exists, "\(look): no Back on the info page")
        tapBack.tap()
        let rightAfter = app.navigationBars.buttons.element(boundBy: 0).label
        attach(app, "\(look)-root-tapback-0 first=\(rightAfter)")
        XCTAssertTrue(teams.waitForExistence(timeout: 10), "\(look): Back did not reach the root\n\(app.debugDescription)")
        pause(1.5)
        let popTrace = attachTrace(app, "\(look)-root-tapback-trace")
        assertPopKeptTheBar(popTrace, "\(look)-root-tapback")

        openCard(app, "\(look)-root")
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if back.exists { back.tap() } else { app.buttons["BackButton"].firstMatch.tap() }
        attach(app, "\(look)-root-5-pop")
        XCTAssertTrue(teams.waitForExistence(timeout: 10), "\(look): Back did not reach the root\n\(app.debugDescription)")
        pause(1.5)
        attach(app, "\(look)-root-6-conversation-again")

        // From a pushed conversation (the "…" menu's Conversations): Back and "…" morph into the page's.
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "\(look): the … button\n\(app.debugDescription)")
        more.tap()
        let conversations = app.buttons["Conversations"].firstMatch
        guard conversations.waitForExistence(timeout: 5) else {
            attach(app, "\(look)-pushed-SKIP no Conversations in the menu")
            return
        }
        conversations.tap()
        let design = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Design")).firstMatch
        guard design.waitForExistence(timeout: 5) else {
            attach(app, "\(look)-pushed-SKIP no Design conversation")
            return
        }
        design.tap()
        let designHeader = app.buttons.matching(identifier: "conversation.header.name")
            .matching(NSPredicate(format: "label == %@", "Design")).firstMatch
        XCTAssertTrue(designHeader.waitForExistence(timeout: 15), "\(look): Design opens\n\(app.debugDescription)")
        pause(2)
        attach(app, "\(look)-pushed-1-conversation")
        openCard(app, "\(look)-pushed", name: designHeader)
        let cardBack = app.navigationBars.buttons.element(boundBy: 0)
        if cardBack.exists { cardBack.tap() } else { app.buttons["BackButton"].firstMatch.tap() }
        attach(app, "\(look)-pushed-5-pop")
        XCTAssertTrue(designHeader.waitForExistence(timeout: 10), "\(look): Back did not reach Design\n\(app.debugDescription)")
        pause(1.5)
        attach(app, "\(look)-pushed-6-conversation-again")
    }

    /// Taps the header's name and checks the info page's bar: the system Back, Edit when the Mac sets the
    /// name, no title over the avatar, and the engine card's pickers.
    @MainActor
    private func openCard(_ app: XCUIApplication, _ step: String, name: XCUIElement? = nil) {
        let header = name ?? app.buttons["conversation.header.name"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 10), "\(step): the header's name\n\(app.debugDescription)")
        header.tap()
        // Mid-push: the bar's items on their way from the conversation's to the info page's.
        attach(app, "\(step)-2-push")
        let card = app.descendants(matching: .any)["chief.settings"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "\(step): Chief's info page\n\(app.debugDescription)")
        pause(1.5)
        let bar = app.navigationBars.firstMatch
        let back = bar.buttons.element(boundBy: 0)
        let edit = bar.buttons["chief.settings.edit"]
        let pickers = ["Harness", "Model", "Effort"].filter { app.buttons[$0].exists || app.staticTexts[$0].exists }
        let teamsUp = app.buttons["chief.teams"].exists && app.buttons["chief.teams"].isHittable
        let reading = "back=\(back.exists ? back.label : "none") edit=\(edit.exists) teams=\(teamsUp) pickers=\(pickers.joined(separator: "+"))"
        attach(app, "\(step)-3-card \(reading)")
        XCTAssertTrue(back.exists && back.isHittable, "\(step): no system Back on the info page: \(reading)")
        XCTAssertFalse(teamsUp, "\(step): the conversation's Teams is still up over the info page")
        // The card scrolled to its engine card (the mode picker), then back to rest.
        app.swipeUp()
        pause(0.8)
        attach(app, "\(step)-4-card-scrolled")
        app.swipeDown()
        pause(0.8)
        // An edge swipe let go a quarter of the way: the pop is cancelled and the card's own bar stays
        // (its Back), not the conversation's Teams and "…" over the card.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 2, dy: 0))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1.2)
        // The card's own title on screen (the list element itself runs past the screen's edges).
        let title = app.staticTexts["chief.settings.title"].firstMatch
        let stillCard = title.exists && app.windows.firstMatch.frame.contains(CGPoint(x: title.frame.midX, y: title.frame.midY))
        let cancelBack = app.navigationBars.firstMatch.buttons.element(boundBy: 0)
        let cancelTeams = app.buttons["chief.teams"].exists && app.buttons["chief.teams"].isHittable
        let cancelReading = "card=\(stillCard) back=\(cancelBack.exists ? cancelBack.label : "none") teams=\(cancelTeams)"
        attach(app, "\(step)-4b-cancelled-swipe \(cancelReading)")
        let swipeTrace = attachTrace(app, "\(step)-4b-bar-trace")
        // The bar's top item is the page on top's once the cancelled swipe has settled.
        if let settled = swipeTrace.split(separator: "\n").last(where: { $0.contains(" idle") }) {
            let top = settled.firstMatch(of: /top=(p\d)/)?.1
            let barTop = settled.firstMatch(of: /barTop=(\w+)/)?.1
            XCTAssertEqual(top.map(String.init), barTop.map(String.init), "\(step): after the cancelled swipe the bar shows another page's items: \(settled)")
        }
        if stillCard {
            XCTAssertFalse(cancelTeams, "\(step): a cancelled edge swipe left the conversation's bar over the card: \(cancelReading)")
            XCTAssertTrue(cancelBack.exists && cancelBack.isHittable, "\(step): no Back after a cancelled edge swipe: \(cancelReading)")
        }
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.chief.aiSharingConsent", "YES", "-cmux-mobile-demo", "new-message-mac-only",
                                "-cmux-mobile-bar-trace"]
        app.launchArguments += TeamSwitcherLaunch.drawer
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    /// The app's frame-by-frame reading of the bar through the last push or pop (``ChiefBarTrace``).
    @MainActor @discardableResult
    private func attachTrace(_ app: XCUIApplication, _ name: String) -> String {
        let probe = app.descendants(matching: .any)["chief.debug.barTrace"].firstMatch
        let text = probe.exists ? (probe.value as? String ?? "(no value)") : "(no trace element)"
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return text
    }

    /// The last pop in `trace` (from the root's appearance to the first idle frame): the bar never
    /// hid on the way (a hide mid pop swaps the bar's items at once, with no morph), and the pop ran
    /// as a system pop does, not in a few frames.
    private func assertPopKeptTheBar(_ trace: String, _ step: String) {
        let lines = trace.split(separator: "\n").map(String.init)
        guard let start = lines.lastIndex(where: { $0.contains("watch willAppear") }) else {
            XCTFail("\(step): no pop in the trace\n\(trace)")
            return
        }
        let pop = Array(lines[start...])
        let end = pop.firstIndex { $0.contains(" idle") } ?? pop.count - 1
        let during = pop[...end]
        XCTAssertFalse(during.contains { $0.contains("hidden=true") }, "\(step): the bar hid during the pop\n\(during.joined(separator: "\n"))")
        let time = { (line: String) in Double(line.split(separator: " ").first ?? "") ?? 0 }
        let length = time(pop[end]) - time(pop[0])
        XCTAssertGreaterThanOrEqual(length, 0.3, "\(step): the pop ran in \(length) s\n\(during.joined(separator: "\n"))")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
