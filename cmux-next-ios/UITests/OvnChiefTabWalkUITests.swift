import XCTest

/// Overnight verification driver for #75476 (the Chief tab). Not part of the PR: it drives the app
/// for the run's screen recording, and its screenshots are the proof (looked at by hand). Asserts are
/// kept to the waits a recording needs; what each step shows is read from the frames.
final class OvnChiefTabWalkUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// Paired (mock, two Macs on the team): the root, its "…" menu, links to the main Chief and to
    /// another conversation, and New Message's pick of the main Chief. Light, then dark.
    @MainActor
    func test1PairedRootMenuAndLinks() {
        for look in ["light", "dark"] {
            let app = launch(["-cmux-mobile-demo", "new-message-mac-only"], look: look, consent: "YES")
            XCTAssertTrue(composer(app).waitForExistence(timeout: 30), "\(look): root composer\n\(app.debugDescription)")
            pause(3)
            note(app, "\(look)-1-root")
            shot(app, "\(look)-1-root")
            let more = app.buttons["conversation.header.trailing"].firstMatch
            XCTAssertTrue(more.waitForExistence(timeout: 10))
            more.tap()
            _ = app.buttons["New Message"].firstMatch.waitForExistence(timeout: 5)
            pause(1.5)
            note(app, "\(look)-2-menu")
            shot(app, "\(look)-2-menu")
            let conversations = app.buttons["Conversations"].firstMatch
            if conversations.exists {
                conversations.tap()
                pause(1.5)
                shot(app, "\(look)-3-menu-conversations")
            }
            dismissMenu(app)
            pause(1)

            // A link to the main Chief while its root shows: nothing is pushed.
            app.open(URL(string: "cmux://conversation/conv_chief_local")!)
            pause(3)
            note(app, "\(look)-4-link-main-chief-on-root")
            shot(app, "\(look)-4-link-main-chief-on-root")
            // A link to another conversation (the Mac's Design channel): pushed over the root.
            app.open(URL(string: "cmux://conversation/conv-design")!)
            pause(3)
            note(app, "\(look)-5-link-design-pushed")
            shot(app, "\(look)-5-link-design-pushed")
            // The main Chief's link again from there: back to the root, not a second copy.
            app.open(URL(string: "cmux://conversation/conv_chief_local")!)
            pause(3)
            note(app, "\(look)-6-link-main-chief-back-to-root")
            shot(app, "\(look)-6-link-main-chief-back-to-root")

            // New Message from the menu, the main Chief picked: New Message stays on its blank page (no second
            // copy of the root's conversation), and a send from its own box lands in the root as the sheet goes.
            if app.openNewMessageFromChief() {
                pause(1)
                shot(app, "\(look)-7-new-message")
                let to = app.textFields["conversation.compose.to"].firstMatch
                to.tap()
                let main = app.cells["conversation.compose.suggestion.chief:mac"].firstMatch
                if main.waitForExistence(timeout: 5) {
                    main.tap()
                    let copy = app.otherElements["conversation.compose.existing"].waitForExistence(timeout: 2)
                    pause(1)
                    note(app, "\(look)-8-new-message-main-chief (second copy under To: \(copy))")
                    shot(app, "\(look)-8-new-message-main-chief")
                    let body = app.inNewMessage(.textView, "conversation.composer.text")
                    if body.waitForExistence(timeout: 5) {
                        body.tap()
                        body.typeText("Via New Message \(look)")
                        app.inNewMessage(.button, "conversation.composer.send").tap()
                        _ = to.waitForNonExistence(timeout: 10)
                        pause(3)
                        note(app, "\(look)-9-after-new-message-send")
                        shot(app, "\(look)-9-after-new-message-send")
                    } else {
                        note(app, "\(look)-9-no-message-box")
                    }
                } else {
                    note(app, "\(look)-8-no-main-chief-row")
                    shot(app, "\(look)-8-no-main-chief-row")
                }
            }
            app.terminate()
        }
    }

    /// A non-demo account, unasked: the first send from the root shows "Chief Uses AI"; nothing is sent
    /// before Agree; Not Now keeps the draft; Agree and Send sends, then Chief answers. Light and dark.
    @MainActor
    func test2ConsentOnTheRoot() {
        for look in ["light", "dark"] {
            let app = launch(["-cmux-mobile-tab", "chief"], look: look, consent: "NO")
            let field = composer(app)
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): root composer\n\(app.debugDescription)")
            pause(2)
            let draft = "Consent check \(look)"
            field.tap()
            field.typeText(draft)
            app.buttons["conversation.composer.send"].firstMatch.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5), "\(look): the send asks first\n\(app.debugDescription)")
            pause(1.5)
            note(app, "\(look)-c1-asks")
            shot(app, "\(look)-c1-asks")
            alert.buttons["Not Now"].tap()
            _ = alert.waitForNonExistence(timeout: 5)
            pause(2)
            note(app, "\(look)-c2-not-now")
            shot(app, "\(look)-c2-not-now")
            // Send again: asked again, and this time Agree and Send.
            app.buttons["conversation.composer.send"].firstMatch.tap()
            if alert.waitForExistence(timeout: 5) {
                pause(1)
                shot(app, "\(look)-c3-asks-again")
                alert.buttons["Agree and Send"].tap()
            }
            pause(6)
            note(app, "\(look)-c4-agreed-sent-reply")
            shot(app, "\(look)-c4-agreed-sent-reply")
            app.terminate()
        }
    }

    /// No Mac on the team (first launch with nothing paired): the top toast and Set Up, no keyboard over
    /// the tab bar. Light and dark.
    @MainActor
    func test3NoMac() {
        for look in ["light", "dark"] {
            let app = launch(["-cmux-mobile-demo", "chief-no-mac"], look: look, consent: "YES")
            _ = app.descendants(matching: .any)["chief.noMac"].firstMatch.waitForExistence(timeout: 30)
            pause(4)
            note(app, "\(look)-n1-no-mac")
            shot(app, "\(look)-n1-no-mac")
            app.terminate()
        }
    }

    /// A true first launch, signed in with no Mac: setup is not done; pass it the way a person does
    /// ("Connect your Mac" → its quiet button), and see where the app lands.
    @MainActor
    func test4FirstLaunchSetupThenChief() {
        let app = XCUIApplication()
        XCUIDevice.shared.appearance = .light
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += english + ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", "light",
                                          "-cmux-mobile-demo", "chief-no-mac"]
        app.launch()
        pause(3)
        shot(app, "light-f1-first-launch")
        app.passFirstRunSetup()
        _ = app.tabBars.firstMatch.waitForExistence(timeout: 20)
        pause(4)
        note(app, "light-f2-after-setup")
        shot(app, "light-f2-after-setup")
        app.terminate()
    }

    /// The App Review demo path through the DEBUG mock demo (CMUX_MOBILE_REVIEW_DEMO=1; never the real
    /// demo account): Workspaces, then the "Chief" tab as the notes now say, a message, Chief's reply,
    /// no consent question. Light and dark.
    @MainActor
    func test5ReviewDemo() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_REVIEW_DEMO"] = "1"
            app.launchArguments += english + ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                              "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                              "-cmuxMobile.chief.aiSharingConsent", "NO"]
            app.launch()
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
            pause(2)
            shot(app, "\(look)-d1-workspaces")
            // Step 4 of the review notes: open the "Chief" tab.
            app.tabBars.buttons["Chief"].tap()
            let field = composer(app)
            XCTAssertTrue(field.waitForExistence(timeout: 20), "\(look): demo Chief's message box\n\(app.debugDescription)")
            pause(2)
            note(app, "\(look)-d2-chief-tab")
            shot(app, "\(look)-d2-chief-tab")
            field.tap()
            field.typeText("How do I open a browser tab?")
            app.buttons["conversation.composer.send"].firstMatch.tap()
            let asked = app.alerts.firstMatch.waitForExistence(timeout: 3)
            note(app, "\(look)-d3-sent (alert shown: \(asked))")
            pause(6)
            shot(app, "\(look)-d3-demo-reply")
            app.terminate()
        }
    }

    // MARK: Helpers

    private let english = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]

    @MainActor
    private func launch(_ arguments: [String], look: String, consent: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += english + ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                          "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", consent]
        app.launchArguments += arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.textViews["conversation.composer.text"].firstMatch
    }

    @MainActor
    private func dismissMenu(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    }

    /// What the frame holds, as text beside it: the header names, the root's Teams button, a Back
    /// button, the tab bar, the keyboard, an alert and the composer's draft.
    @MainActor
    private func note(_ app: XCUIApplication, _ name: String) {
        let headers = app.buttons.matching(identifier: "conversation.header.name").allElementsBoundByIndex.map(\.label)
        let menuItems = app.collectionViews.buttons.allElementsBoundByIndex.prefix(40).map(\.label)
        let alert = app.alerts.firstMatch
        let lines = [
            "headers=\(headers)",
            "teams=\(app.buttons["chief.teams"].firstMatch.exists)",
            "back=\(app.navigationBars.buttons["BackButton"].exists || app.buttons["conversation.header.leading"].firstMatch.exists)",
            "tabbar=\(app.tabBars.firstMatch.exists)",
            "keyboard=\(app.keyboards.firstMatch.exists)",
            "alert=\(alert.exists ? alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ") : "none")",
            "alertButtons=\(alert.exists ? alert.buttons.allElementsBoundByIndex.map(\.label) : [])",
            "draft=\(String(describing: composer(app).value ?? ""))",
            "messages=\(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message.")).allElementsBoundByIndex.suffix(4).map(\.label))",
            "noMac=\(app.descendants(matching: .any)["chief.noMac"].firstMatch.exists) setUp=\(app.buttons["chief.noMac.setUp"].firstMatch.exists)",
            "texts=\(app.staticTexts.allElementsBoundByIndex.prefix(30).map(\.label))",
            "menu=\(menuItems)",
        ]
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = "note-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
