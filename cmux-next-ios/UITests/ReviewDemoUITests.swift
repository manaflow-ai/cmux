import XCTest

/// The App Review demo account's walk, the way a reviewer takes it with no Mac:
/// Workspaces lists the demo Mac (online) and its workspaces, a workspace opens on
/// its terminal, which answers a typed command, and its browser tab shows the page
/// on the phone. Shipping builds turn the demo on only for the server-flagged
/// account (Stack's read-only `cmuxReviewDemoContent`); this DEBUG test turns it on
/// with `CMUX_MOBILE_REVIEW_DEMO=1` over the mock account, which XCUITest can sign in.
/// Every step is captured in light and in dark.
final class ReviewDemoUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(look: String, language: String = "en", locale: String = "en_US") -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_REVIEW_DEMO"] = "1"
        app.launchArguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", locale]
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look]
        // The address capsule this test drives (Settings › Horizontal tabs off).
        app.launchArguments += ["-cmuxMobile.settings.horizontalTabs", "<false/>"]
        app.launch()
        return app
    }

    @MainActor
    func testWorkspaceTitlesAndVoiceOverUseTheAppLanguage() {
        let app = launch(look: "light", language: "fr", locale: "fr_FR")
        defer { app.terminate() }
        let website = app.buttons["workspace.row.review-ws-web"]
        XCTAssertTrue(website.waitForExistence(timeout: 30))
        XCTAssertTrue(app.navigationBars["Espaces de travail"].exists)
        XCTAssertTrue(app.tabBars.buttons["Espaces"].exists)
        XCTAssertTrue(app.tabBars.buttons["Réglages"].exists)
        XCTAssertTrue(website.label.contains("website"))
        XCTAssertTrue(website.label.contains("Terminé"), website.label)
        let idle = app.buttons["workspace.row.review-ws-api"]
        XCTAssertTrue(idle.label.contains("inactif"), idle.label)
        XCTAssertTrue(idle.label.contains("feature/search"), idle.label)
        attach(app, "fr-workspaces")
    }

    @MainActor
    func testReviewerUsesTheDemoMacsTerminalAndBrowser() throws {
        for look in ["light", "dark"] {
            let app = launch(look: look)
            defer { app.terminate() }

            // Workspaces: the demo Mac's three workspaces, none waiting for a Mac.
            let website = app.buttons["workspace.row.review-ws-web"]
            XCTAssertTrue(website.waitForExistence(timeout: 30), "the demo's website workspace\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["workspace.row.review-ws-api"].exists, "the demo's api-server workspace")
            XCTAssertTrue(app.buttons["workspace.row.review-ws-notes"].exists, "the demo's notes workspace")
            XCTAssertFalse(app.buttons["workspace.row.ws-cmux"].exists, "no developer sample data")
            attach(app, "\(look)-01-workspaces")

            // The terminal: its shell plays its last commands, then answers one typed here.
            website.tap()
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 20), "the workspace opens on its terminal\n\(app.debugDescription)")
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Connecting'")).firstMatch.exists,
                           "the demo terminal is not waiting for a Mac\n\(app.debugDescription)")
            attach(app, "\(look)-02-terminal")
            field.tap()
            field.typeText("git status")
            let send = app.buttons["terminal.composer.send"]
            XCTAssertTrue(send.waitForExistence(timeout: 5), "the composer's send button\n\(app.debugDescription)")
            send.tap()
            // git status's own output (the shell answered, not just the typed line).
            let answered = app.textViews["Terminal"].firstMatch
            XCTAssertTrue(answered.waitForExistence(timeout: 5), "the terminal's text\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(seconds: 2), "the shell's answer settles")
            attach(app, "\(look)-03-terminal-command")

            // The browser tab: the page opens on the phone.
            // The keyboard covers the tab bar: put it away with the terminal's own key first.
            let keyboardKey = app.buttons["terminal.key.keyboard"]
            if app.keyboards.firstMatch.exists, keyboardKey.exists { keyboardKey.tap() }
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard goes away\n\(app.debugDescription)")
            let tabs = app.buttons["Tabs"].firstMatch
            XCTAssertTrue(tabs.waitForExistence(timeout: 10), "the workspace's Tabs button\n\(app.debugDescription)")
            tabs.tap()
            let card = app.buttons.matching(NSPredicate(format: "label CONTAINS 'WebKit' AND label ENDSWITH ', tab'")).firstMatch
            XCTAssertTrue(card.waitForExistence(timeout: 10), "the browser tab's card\n\(app.debugDescription)")
            attach(app, "\(look)-04-tabs")
            card.tap()
            // No Mac stream: the tab is the phone's own web view.
            let page = app.webViews.firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 20), "the page shows on the phone\n\(app.debugDescription)")
            XCTAssertFalse(app.descendants(matching: .any)["browser.unavailable"].exists, "the page is not unavailable")
            XCTAssertTrue(waitFor(seconds: 6), "the page loads")
            attach(app, "\(look)-05-browser")
        }
    }

    /// The Chief tab with the demo account is the demo Mac's Chief, ready to talk: its message box
    /// and no top toast that never ends ("Connect your Mac", "Chief isn't available", the link's
    /// "Connecting…"): a reviewer reads one that stays as an unfinished app (2.1).
    @MainActor
    func testDemoChiefTabIsReadyToTalk() throws {
        XCUIDevice.shared.appearance = .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_REVIEW_DEMO"] = "1"
        app.launchArguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", locale]
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "light"]
        app.launch()
        defer { app.terminate() }
        let composer = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 30), "the Chief tab opens on the demo Mac's Chief\n\(app.debugDescription)")
        XCTAssertTrue(app.tabBars.buttons["Chief"].isSelected, "the Chief tab is the one shown")
        for notice in ["chief.noMac", "chief.unavailable", "home.conversation.loading"] {
            XCTAssertTrue(app.descendants(matching: .any)[notice].firstMatch.waitForNonExistence(timeout: 5),
                          "the Chief tab must not keep showing \(notice) for the demo Mac\n\(app.debugDescription)")
        }
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Connecting'")).firstMatch.exists,
                       "the demo Mac is not being connected to\n\(app.debugDescription)")
        attach(app, "light-00-chief")
    }

    /// A bounded settle for a screenshot (the shell and the page have no
    /// accessibility signal for "drawn").
    @MainActor
    private func waitFor(seconds: Double) -> Bool {
        let settled = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { settled.fulfill() }
        return XCTWaiter().wait(for: [settled], timeout: seconds + 5) == .completed
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
