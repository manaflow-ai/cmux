import XCTest

/// I61: a Mac's `localhost` page whose dev server isn't running, on the phone
/// (`cmux-next-ios-sim.sh test ui=BrowserLocalhostErrorUITests`). Through the real placement rule,
/// `LocalhostForwarder` and the production tab page (`BrowserPlacementDemoRoot`), with a Mac that
/// refuses the port in its own words. Light and dark, and the largest accessibility text size.
final class BrowserLocalhostErrorUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// A tab the Mac restored after a restart (an update), listed under a new surface id: it is
    /// not a new tab, so it stays mirrored and shows what the Mac's tab shows.
    @MainActor
    func testARestoredTabStaysMirrored() {
        for look in ["light", "dark"] {
            let app = launch("localhost-restored", choice: "automatic", look: look)
            XCTAssertTrue(app.descendants(matching: .any)["browser.placement.caption"].waitForExistence(timeout: 20))
            pause(4)
            attach(app, "restored-\(look)")
            app.terminate()
        }
    }

    /// A new tab Automatic put on the phone whose page can't load there goes back to the mirror.
    @MainActor
    func testANewTabWhosePageCantLoadGoesBackToTheMirror() {
        for look in ["light", "dark"] {
            let app = launch("localhost-down", choice: "automatic", look: look)
            XCTAssertTrue(app.descendants(matching: .any)["browser.placement.caption"].waitForExistence(timeout: 20))
            // The phone tried the page, the Mac refused it, and the tab went back to the mirror.
            let mirrored = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "then mirrored")).firstMatch
            XCTAssertTrue(mirrored.waitForExistence(timeout: 25), "back to the mirror\n\(app.debugDescription)")
            // The demo draws the Mac's page on the stream page (a frame for the shot, not asserted).
            let macPage = app.descendants(matching: .any).matching(NSPredicate(format: "value == %@", "demo-mac-page")).firstMatch
            if !macPage.waitForExistence(timeout: 15) { add(XCTAttachment(string: "no demo Mac page\n\(app.debugDescription)")) }
            pause(2)
            attach(app, "new-automatic-\(look)")
            app.terminate()
        }
    }

    /// A tab kept on the phone (Always on iPhone, or Open on iPhone): the page says the server on
    /// the Mac isn't running, in the system's empty-state style, with normal-size buttons.
    @MainActor
    func testTheErrorStateOnThePhone() {
        let sizes: [(String, [String])] = [
            ("default", []),
            ("ax-xxxl", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ]
        for (size, extra) in sizes {
            for look in ["light", "dark"] {
                let app = launch("localhost-down", choice: "phone", look: look, extra: extra)
                let problem = app.descendants(matching: .any)["browser.native.problem"]
                XCTAssertTrue(problem.waitForExistence(timeout: 25), "the page's state\n\(app.debugDescription)")
                pause(2)
                attach(app, "phone-\(size)-\(look)")
                let mirror = app.buttons["browser.native.mirror"]
                if size == "default", mirror.waitForExistence(timeout: 3) {
                    // A normal control, not a full-width slab.
                    XCTAssertLessThan(mirror.frame.width, app.frame.width * 0.75, "mirror button \(mirror.frame)")
                    XCTAssertLessThan(mirror.frame.height, 60, "mirror button \(mirror.frame)")
                }
                app.terminate()
            }
        }
    }

    /// A mirrored page only the Mac can load (its `localhost` when the Mac doesn't forward it):
    /// the page menu has no Open on iPhone row that could only refuse with a toast. A public page
    /// keeps the row.
    @MainActor
    func testAMacOnlyPageOffersNoOpenOnIPhone() {
        for (kind, offered) in [("localhost", false), ("public", true)] {
            for look in ["light", "dark"] {
                let app = launch(kind, choice: "stream", look: look)
                XCTAssertTrue(app.descendants(matching: .any)["browser.placement.caption"].waitForExistence(timeout: 20))
                pause(2)
                let menu = app.buttons["Page Menu"].firstMatch
                XCTAssertTrue(menu.waitForExistence(timeout: 10), "page menu\n\(app.debugDescription)")
                menu.tap()
                XCTAssertTrue(row(app, "Copy Link").waitForExistence(timeout: 5), "the menu is open\n\(app.debugDescription)")
                pause(1)
                attach(app, "menu-\(kind)-\(look)")
                let open = row(app, "Open on iPhone")
                XCTAssertEqual(open.exists, offered, "Open on iPhone for \(kind)")
                if open.exists, !offered {
                    // What a refusal looked like: a toast after the tap.
                    open.tap()
                    pause(1.5)
                    attach(app, "menu-\(kind)-tapped-\(look)")
                }
                app.terminate()
            }
        }
    }

    @MainActor private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    @MainActor private func launch(_ kind: String, choice: String, look: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-placement", kind, "-cmuxMobile.settings.browserOpenDefault", choice,
                                "-cmux-mobile-gallery-appearance", look] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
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
