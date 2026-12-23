import XCTest

/// Aziz, 2026-12-22, on iPhone Duo's inner display beside the Workspaces list: the tab grid's cards
/// were far too tall ("height should be based off of aspect ratio when fitting in the given width of
/// the right side of the sidebar list"). A card has the shape of the area its tab shows in: between
/// the page's top bar and its key row and composer, and between the side insets.
///
/// Walks portrait and landscape, with the list shown and hidden where there is one, saves the page
/// and the grid of each, and measures a card against the page. Run it on each kind of device:
///
///     scripts/ios-live/ios-live test test ui=TabGridCardShapeUITests device=iPhone,Duo
///     scripts/ios-live/ios-live test test ui=TabGridCardShapeUITests device=ipad-air-11
///     scripts/ios-live/ios-live test test ui=TabGridCardShapeUITests
final class TabGridCardShapeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testCardsHaveTheShapeOfTheirPage() throws {
        let device = XCUIDevice.shared
        let oldOrientation = device.orientation
        defer { device.orientation = oldOrientation }
        device.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.settings.appearance", "dark", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-term-no-intro"]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 20), app.debugDescription)
        row.tap()
        let tabs = app.buttons["workspace.tabs"]
        XCTAssertTrue(tabs.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        // A terminal: its key row and composer are what a card ends above.
        tabs.tap()
        let terminal = cards(app).element(boundBy: 1)
        XCTAssertTrue(terminal.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        terminal.tap()

        let toggle = app.buttons["workspace.sidebarToggle"]
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            device.orientation = orientation
            let window = app.windows.firstMatch
            // A square-ish or two-display window may keep its shape; the walk measures what it has.
            _ = window.wait(for: \.frame.isLandscape, toEqual: orientation.isLandscape, timeout: 5)
            let side = orientation.isLandscape ? "landscape" : "portrait"
            measure(app, tabs: tabs, name: side)
            guard toggle.exists, toggle.isHittable else { continue }
            let shown = row.isHittable
            toggle.tap()
            _ = row.wait(for: \.isHittable, toEqual: !shown, timeout: 5)
            measure(app, tabs: tabs, name: "\(side)-\(shown ? "list-hidden" : "list-shown")")
            toggle.tap()
            _ = row.wait(for: \.isHittable, toEqual: shown, timeout: 5)
        }
    }

    @MainActor private func cards(_ app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
    }

    /// The page's area against a card's shape, on the page and grid as they are now.
    @MainActor private func measure(_ app: XCUIApplication, tabs: XCUIElement, name: String) {
        XCTAssertTrue(tabs.wait(for: \.isHittable, toEqual: true, timeout: 15), "\(name): \(app.debugDescription)")
        let attach = app.buttons["terminal.composer.attach"].firstMatch
        XCTAssertTrue(attach.waitForExistence(timeout: 10), "\(name): \(app.debugDescription)")
        capture(app, "\(name)-page")
        let top = tabs.frame.maxY, composer = attach.frame.minY
        tabs.tap()
        let done = app.buttons["tabs.overview.done"].firstMatch
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 15), "\(name): \(app.debugDescription)")
        let left = cards(app).element(boundBy: 0), right = cards(app).element(boundBy: 1)
        XCTAssertTrue(left.waitForExistence(timeout: 5) && right.exists, "\(name): \(app.debugDescription)")
        capture(app, "\(name)-grid")
        // The band the grid lays out in: its outside margins are 16 pt.
        var last = right.frame
        for card in cards(app).allElementsBoundByIndex where abs(card.frame.minY - left.frame.minY) < 1 && card.frame.maxX > last.maxX {
            last = card.frame
        }
        let width = last.maxX + 16 - (left.frame.minX - 16)
        let ratio = left.frame.height / left.frame.width
        // The page's content ends above the key row, which rests on the composer (at most 80 pt
        // with its margins); the top bar's own margin is at most 16.
        let tallest = (composer - top) / width, shortest = (composer - top - 96) / width
        print("TABCARDSHAPE \(name) window=\(app.frame.size) band=\(width) page=\(top)...\(composer) card=\(left.frame.size) ratio=\(ratio) want=\(shortest)...\(tallest)")
        XCTAssertLessThanOrEqual(ratio, tallest + 0.03, "\(name): the card is taller than its page's area")
        XCTAssertGreaterThanOrEqual(ratio, shortest - 0.03, "\(name): the card is shorter than its page's area")
        // Done's glass can report its whole row: tap the trailing checkmark.
        let rect = done.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: rect.maxX - rect.height / 2, dy: rect.midY)).tap()
        XCTAssertTrue(tabs.wait(for: \.isHittable, toEqual: true, timeout: 10), name)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        // The window, not a screen: iPhone Duo has two, and the app is not always on the main one.
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "tab-card-shape-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}

private extension CGRect {
    var isLandscape: Bool { width > height }
}
