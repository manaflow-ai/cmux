import XCTest

/// A web page's ≡ (the bottom row's page menu) on the mock strip workspace, in light and dark, with
/// a long Mac name: the menu as it opens, its More submenu, and the page opened on the iPhone
/// (Mirror from Mac). The menu stays clear of the bottom row, on screen, and every row is one line.
/// Each state is a screenshot (`webmenu-<appearance>-<state>`):
///
///     scripts/ci/ios-sim-run --ref SHA --arg test --arg ui=WebPageMenuUITests --arg video \
///       --artifact artifacts/ios-sim/evidence.zip
final class WebPageMenuUITests: XCTestCase {
    static let longMac = "Aziz's MacBook Pro (NIGHTLY)"

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testWebPageMenuLight() { run("light") }
    @MainActor func testWebPageMenuDark() { run("dark") }

    @MainActor
    private func run(_ appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_ACTIVE_ID"] = "t-strip-docs"
        app.launchEnvironment["CMUX_MOBILE_MOCK_MAC_NAME"] = Self.longMac
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top",
                                // The short menu is the `full` variant; PageMenuVariantsUITests leaves another behind.
                                "-devswitch.tabs.pageMenu", "full"]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else { return XCTFail("workspace row\n\(app.debugDescription)") }
        row.tap()
        let menuButton = app.buttons["browser.pageMenu"].firstMatch
        guard menuButton.waitForExistence(timeout: 15) else { return XCTFail("the web page's ≡\n\(app.debugDescription)") }
        pause(2)
        shot(app, "\(appearance)-0-page")
        let address = app.descendants(matching: .any)["browser.bottomSearch"].firstMatch

        // 1. The menu as it opens.
        menuButton.tap()
        let copy = app.buttons["Copy Link"].firstMatch
        guard copy.waitForExistence(timeout: 5) else { return XCTFail("the menu did not open\n\(app.debugDescription)") }
        pause(0.8)
        shot(app, "\(appearance)-1-menu")
        checkRows(app, address, "\(appearance) menu")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "MacBook")).firstMatch.exists,
                       "\(appearance): a row names the Mac")

        // 2. More.
        let more = app.buttons["More"].firstMatch
        if more.waitForExistence(timeout: 3) {
            more.tap()
            XCTAssertTrue(app.buttons["Rename Tab…"].firstMatch.waitForExistence(timeout: 3), "\(appearance): More's rows\n\(app.debugDescription)")
            pause(0.8)
            shot(app, "\(appearance)-2-more")
        } else {
            XCTFail("\(appearance): no More row\n\(app.debugDescription)")
        }
        dismissMenu(app)

        // 3. Open on iPhone, then the menu again: Mirror from Mac.
        menuButton.tap()
        let onPhone = app.buttons["Open on iPhone"].firstMatch
        if onPhone.waitForExistence(timeout: 5) {
            onPhone.tap()
            pause(2)
            menuButton.tap()
            let mirror = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Mirror from'")).firstMatch
            XCTAssertTrue(mirror.waitForExistence(timeout: 5), "\(appearance): no Mirror row\n\(app.debugDescription)")
            pause(0.8)
            shot(app, "\(appearance)-3-mirror")
            checkRows(app, address, "\(appearance) mirror menu")
            if mirror.exists { mirror.tap() } else { dismissMenu(app) }
        } else {
            shot(app, "\(appearance)-3-no-open-on-iphone")
            dismissMenu(app)
        }
    }

    /// The open menu's rows: above the bottom row, inside the screen, one line each.
    @MainActor
    private func checkRows(_ app: XCUIApplication, _ address: XCUIElement, _ label: String) {
        let width = app.frame.width
        for title in ["Copy Link", "Close Tab"] {
            let item = app.buttons[title].firstMatch
            guard item.exists else { XCTFail("\(label): no \(title)"); continue }
            if address.exists {
                XCTAssertLessThanOrEqual(item.frame.maxY, address.frame.minY + 1, "\(label): \(title) is over the bottom row")
            }
            XCTAssertGreaterThanOrEqual(item.frame.minX, 0, "\(label): \(title) off the screen")
            XCTAssertLessThanOrEqual(item.frame.maxX, width, "\(label): \(title) off the screen")
            // A one-line row is under 60 pt tall at the default text size.
            XCTAssertLessThan(item.frame.height, 60, "\(label): \(title) is \(item.frame.height) pt tall")
        }
    }

    @MainActor
    private func dismissMenu(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.15)).tap()
        _ = app.buttons["Close Tab"].firstMatch.waitForNonExistence(timeout: 3)
        pause(0.6)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "webmenu-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
