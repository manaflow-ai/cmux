import XCTest

/// Sign-ins from Macs, walked on the production alert, tab page and Settings pages
/// (`BrowserSignInDemoRoot`): the Mac's new tab at its dev server's sign-in-only page opens on
/// the iPhone (On iPhone, the default), asks "Use your sign-in from …?", and each answer's
/// page shows whether the request carried the Mac's cookie. Then each Mac's choice in Settings
/// (none, one and several Macs; Ask, Always Allow, Never Allow), the Mac's switch off, an older
/// Mac, and the Mac refusing an incognito tab. Light and dark; every step is an attachment.
final class BrowserSignInConsentUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let title = "Use your sign-in from “Aziz's MacBook Pro”?"

    // MARK: The alert and each answer

    @MainActor
    func testTheAlertAndEachAnswerInLightAndDark() {
        for look in ["light", "dark"] {
            for (button, slug, signedIn, after) in [("Allow", "allow", true, "Ask"),
                                                    ("Always Allow", "always-allow", true, "Always Allow"),
                                                    ("Don't Allow", "dont-allow", false, "Never Allow")] {
                let app = launch("ask", look: look)
                let alert = app.alerts.firstMatch
                XCTAssertTrue(alert.waitForExistence(timeout: 30), "\(look) \(slug): the alert\n\(app.debugDescription)")
                XCTAssertTrue(alert.staticTexts[Self.title].exists, "the alert names the Mac")
                XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "localhost opens signed in")).firstMatch.exists,
                              "the alert names the site")
                XCTAssertEqual(alert.buttons.count, 3)
                for title in ["Allow", "Always Allow", "Don't Allow"] {
                    XCTAssertTrue(alert.buttons[title].exists, title)
                }
                if slug == "allow" {
                    pause(0.8)
                    attach(app, "alert-\(look)")
                }
                alert.buttons[button].tap()
                XCTAssertTrue(page(app, signedIn: signedIn).waitForExistence(timeout: 20),
                              "\(look) \(slug): signed \(signedIn ? "in" : "out")\n\(app.debugDescription)")
                XCTAssertFalse(app.alerts.firstMatch.exists)
                XCTAssertTrue(caption(app).label.contains("choice: \(after)"), "\(slug) leaves the Mac on \(after): \(caption(app).label)")
                pause(0.8)
                attach(app, "answer-\(slug)-\(look)")
                app.terminate()
            }
        }
    }

    // MARK: The Mac's choice set in Settings

    @MainActor
    func testEachMacChoiceWithoutTheAlert() {
        for (choice, signedIn) in [("always", true), ("never", false)] {
            for look in ["light", "dark"] {
                let app = launch("ask", look: look, extra: ["-cmux-mobile-signin-choice", choice])
                XCTAssertTrue(page(app, signedIn: signedIn).waitForExistence(timeout: 30), "\(choice)\n\(app.debugDescription)")
                XCTAssertFalse(app.alerts.firstMatch.exists, "\(choice): no alert")
                XCTAssertTrue(caption(app).label.contains(choice == "always" ? "trigger=allowed_on_iphone" : "not asked"),
                              "\(choice): \(caption(app).label)")
                pause(0.8)
                attach(app, "choice-\(choice)-\(look)")
                app.terminate()
            }
        }
    }

    // MARK: Macs that don't hand over, and a refusal

    @MainActor
    func testTheMacsSwitchOffSaysSoOnceAndStaysSignedOut() {
        for look in ["light", "dark"] {
            let app = launch("switch-off", look: look)
            XCTAssertTrue(page(app, signedIn: false).waitForExistence(timeout: 30), app.debugDescription)
            XCTAssertFalse(app.alerts.firstMatch.exists, "no alert: the Mac would refuse")
            let toast = app.descendants(matching: .any)["browser.signin.toast"]
            XCTAssertTrue(toast.waitForExistence(timeout: 5), "the one line")
            XCTAssertTrue(toast.label.contains("Share Cookies and Site Data on iPhone"), toast.label)
            pause(0.5)
            attach(app, "switch-off-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testAnOlderMacNeitherAsksNorSaysAnything() {
        let app = launch("older-mac", look: "light")
        XCTAssertTrue(page(app, signedIn: false).waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["browser.signin.toast"].exists)
        pause(0.8)
        attach(app, "older-mac-light")
        app.terminate()
    }

    @MainActor
    func testAnIncognitoTabIsRefusedAndThePageStaysSignedOut() {
        for look in ["light", "dark"] {
            let app = launch("refused", look: look)
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 30), app.debugDescription)
            alert.buttons["Allow"].tap()
            XCTAssertTrue(page(app, signedIn: false).waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(caption(app).label.contains("forbidden"), caption(app).label)
            XCTAssertFalse(app.descendants(matching: .any)["browser.signin.toast"].exists, "no special handling")
            pause(0.8)
            attach(app, "incognito-refused-\(look)")
            app.terminate()
        }
    }

    // MARK: Settings → Browser → Sign-ins from Macs

    @MainActor
    func testSettingsListsEachMacWithItsOwnChoice() {
        for look in ["light", "dark"] {
            // No Macs.
            var app = launch("settings", look: look, extra: ["-cmux-mobile-signin-macs", "0"])
            let none = app.staticTexts["settings.browser.signIns.none"]
            scrollTo(none, in: app)
            XCTAssertTrue(none.waitForExistence(timeout: 20), app.debugDescription)
            attach(app, "settings-no-macs-\(look)")
            app.terminate()

            // One Mac, in each value.
            for (choice, title) in [("ask", "Ask"), ("always", "Always Allow"), ("never", "Never Allow")] {
                app = launch("settings", look: look, extra: ["-cmux-mobile-signin-macs", "1", "-cmux-mobile-signin-choice", choice])
                let row = app.buttons["settings.browser.signIns.mac.demo-signin-mac"]
                scrollTo(row, in: app)
                XCTAssertTrue(row.waitForExistence(timeout: 20), app.debugDescription)
                XCTAssertTrue(row.label.contains(title), "\(choice): \(row.label)")
                attach(app, "settings-one-mac-\(choice)-\(look)")
                app.terminate()
            }

            // Several Macs, one of each value.
            app = launch("settings", look: look, extra: ["-cmux-mobile-signin-macs", "3"])
            let rows = [("demo-signin-mac", "Ask"), ("demo-mac-studio", "Always Allow"), ("demo-mac-mini", "Never Allow")]
            scrollTo(app.buttons["settings.browser.signIns.mac.demo-mac-mini"], in: app)
            for (id, title) in rows {
                let row = app.buttons["settings.browser.signIns.mac.\(id)"]
                XCTAssertTrue(row.waitForExistence(timeout: 10), id)
                XCTAssertTrue(row.label.contains(title), "\(id): \(row.label)")
            }
            attach(app, "settings-several-macs-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testAMacsPagePicksEachChoice() {
        for look in ["light", "dark"] {
            let app = launch("settings", look: look, extra: ["-cmux-mobile-signin-macs", "1"])
            let row = app.buttons["settings.browser.signIns.mac.demo-signin-mac"]
            scrollTo(row, in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 20), app.debugDescription)
            row.tap()
            XCTAssertTrue(app.navigationBars["Aziz's MacBook Pro"].waitForExistence(timeout: 10), app.debugDescription)
            for (choice, title) in [("always", "Always Allow"), ("never", "Never Allow"), ("ask", "Ask")] {
                let button = app.buttons["settings.browser.signIns.choice.\(choice)"]
                XCTAssertTrue(button.waitForExistence(timeout: 5), choice)
                button.tap()
                pause(0.8)
                XCTAssertTrue(button.isSelected, "\(choice) checked")
                attach(app, "mac-page-\(choice)-\(look)")
                app.navigationBars.buttons.element(boundBy: 0).tap()
                XCTAssertTrue(row.waitForExistence(timeout: 5))
                XCTAssertTrue(row.label.contains(title), "the row shows \(title): \(row.label)")
                if look == "light" { attach(app, "settings-after-\(choice)-\(look)") }
                row.tap()
                XCTAssertTrue(app.navigationBars["Aziz's MacBook Pro"].waitForExistence(timeout: 5))
            }
            app.terminate()
        }
    }

    @MainActor
    func testEachMacsPageSaysWhetherItsSwitchIsOn() {
        for (id, slug, words) in [("demo-signin-mac", "on", "shares its sign-ins"),
                                  ("demo-mac-studio", "off", "is off on Studio Mac"),
                                  ("demo-mac-mini", "older", "must be on")] {
            let app = launch("settings", look: "light", extra: ["-cmux-mobile-signin-macs", "3", "-cmux-mobile-signin-open-mac", id])
            let footer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
            XCTAssertTrue(footer.waitForExistence(timeout: 20), "\(id)\n\(app.debugDescription)")
            pause(0.5)
            attach(app, "mac-page-switch-\(slug)-light")
            app.terminate()
        }
    }

    @MainActor
    func testRemovingSignInsAsksFirst() {
        for look in ["light", "dark"] {
            let app = launch("settings", look: look, extra: ["-cmux-mobile-signin-macs", "3", "-cmux-mobile-signin-stored"])
            let removeAll = app.buttons["settings.browser.signIns.removeAll"]
            scrollTo(removeAll, in: app)
            XCTAssertTrue(removeAll.waitForExistence(timeout: 20), "a Mac keeps sign-ins here\n\(app.debugDescription)")
            attach(app, "settings-stored-\(look)")
            removeAll.tap()
            // SwiftUI puts a dialog button's identifier on two nested elements: take the first.
            let confirmAll = app.buttons["settings.browser.signIns.removeAll.confirm"].firstMatch
            XCTAssertTrue(confirmAll.waitForExistence(timeout: 5), "Remove All asks first")
            pause(0.8)
            attach(app, "remove-all-confirm-\(look)")
            dismissConfirmation(in: app)
            XCTAssertTrue(confirmAll.waitForNonExistence(timeout: 5), "dismissed, nothing removed")

            let row = app.buttons["settings.browser.signIns.mac.demo-signin-mac"]
            scrollTo(row, in: app)
            row.tap()
            let remove = app.buttons["settings.browser.signIns.remove"]
            XCTAssertTrue(remove.waitForExistence(timeout: 10))
            XCTAssertTrue(remove.isEnabled, "the Mac's pages keep sign-ins here")
            attach(app, "mac-page-stored-\(look)")
            remove.tap()
            let confirm = app.buttons["settings.browser.signIns.remove.confirm"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Remove Sign-ins asks first")
            pause(0.8)
            attach(app, "remove-confirm-\(look)")
            confirm.tap()
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }

    // MARK: Helpers

    /// iOS 26 shows a confirmation dialog as a popover on its button, with no Cancel button: a tap
    /// outside it dismisses it. An action sheet (no anchor) still has Cancel.
    @MainActor private func dismissConfirmation(in app: XCUIApplication) {
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists, cancel.isHittable { cancel.tap(); return }
        let outside = app.otherElements["PopoverDismissRegion"].firstMatch
        if outside.exists { outside.tap(); return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
    }

    @MainActor private func launch(_ scene: String, look: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-signin", scene, "-cmuxMobile.settings.appearance", look] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    /// The demo dev server's page: "Welcome back, Aziz" with the Mac's cookie, else its sign-in page.
    @MainActor private func page(_ app: XCUIApplication, signedIn: Bool) -> XCUIElement {
        app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", signedIn ? "Welcome back, Aziz" : "Sign in to Acme")).firstMatch
    }

    @MainActor private func caption(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["browser.signin.caption"]
    }

    @MainActor private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !(element.exists && element.isHittable) { app.swipeUp() }
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
