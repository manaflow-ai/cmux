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
        // By its place, not `isHittable`: the row's live status keeps XCUITest from finding its point.
        guard row.waitForExistence(timeout: 60) else { return XCTFail(app.debugDescription) }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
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
            // The iPhone app stays in portrait: nothing more to measure there.
            guard window.wait(for: \.frame.isLandscape, toEqual: orientation.isLandscape, timeout: 8) else { continue }
            let side = orientation.isLandscape ? "landscape" : "portrait"
            measure(app, tabs: tabs, name: side)
            guard toggle.exists, toggle.isHittable else { continue }
            // The toggle leads the page: past the list while it shows, by the window's edge without it.
            let shown = toggle.frame.isPastList
            toggle.tap()
            XCTAssertTrue(toggle.wait(for: \.frame.isPastList, toEqual: !shown, timeout: 10), "\(side): the list stayed")
            measure(app, tabs: tabs, name: "\(side)-\(shown ? "list-hidden" : "list-shown")")
            toggle.tap()
            XCTAssertTrue(toggle.wait(for: \.frame.isPastList, toEqual: shown, timeout: 10), "\(side): the list did not return")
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
        // One snapshot of the tree: a query read element by element can lose one on the way.
        let buttons = gridButtons(app)
        let elements = buttons.filter { $0.label.hasSuffix(", tab") }.map(\.frame)
        guard let first = elements.min(by: { ($0.minY, $0.minX) < ($1.minY, $1.minX) }),
              let last = elements.filter({ abs($0.minY - first.minY) < 1 }).max(by: { $0.maxX < $1.maxX }) else {
            return XCTFail("\(name): no cards\n\(app.debugDescription)")
        }
        let closes = buttons.filter { $0.identifier == "xmark" }.map(\.frame)
        let card = drawnCard(first, closes)
        // The band the grid lays out in: its outside margins are 16 pt. A row short of cards ends
        // early, and its band at the window's edge; a full one may end at a side strip (Duo, 84 pt).
        let filled = drawnCard(last, closes).maxX + 16, edge = app.frame.maxX
        let width = (edge - filled < 100 ? filled : edge) - (card.minX - 16)
        let ratio = card.height / card.width
        // The page's content ends above the key row, which rests on the composer (at most 80 pt
        // with its margins); the top bar's own margin is at most 16.
        let tallest = (composer - top) / width, shortest = (composer - top - 96) / width
        let numbers = "\(name): window \(app.frame.size), page \(top) to \(composer) and \(width) wide, card \(card) (its element \(first)), ratio \(ratio) for \(shortest) to \(tallest)"
        let note = XCTAttachment(string: numbers)
        note.name = "tab-card-shape-\(name)-numbers"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertLessThanOrEqual(ratio, tallest + 0.03, "the card is taller than its page's area: \(numbers)")
        XCTAssertGreaterThanOrEqual(ratio, shortest - 0.03, "the card is shorter than its page's area: \(numbers)")
        // Done's glass can report its whole row: tap the trailing checkmark.
        let rect = done.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: rect.maxX - rect.height / 2, dy: rect.midY)).tap()
        XCTAssertTrue(tabs.wait(for: \.isHittable, toEqual: true, timeout: 10), name)
    }

    @MainActor private func gridButtons(_ app: XCUIApplication) -> [(label: String, identifier: String, frame: CGRect)] {
        guard let root = try? app.snapshot() else { return [] }
        var out: [(label: String, identifier: String, frame: CGRect)] = []
        var stack: [any XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            if node.elementType == .button { out.append((node.label, node.identifier, node.frame)) }
            stack.append(contentsOf: node.children)
        }
        return out
    }

    /// The card as drawn. On iPad its element is the card and its title row (23 pt). On iPhone the
    /// element is framed loosely (as in `TabGridEdgesUITests`): the card is centred on it, its Close
    /// button sits in its top trailing corner, and its height is the rows' pitch less the title row
    /// and the gap under it (23 + 16).
    @MainActor private func drawnCard(_ element: CGRect, _ closes: [CGRect]) -> CGRect {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let close = closes.first(where: { element.contains(CGPoint(x: $0.midX, y: $0.midY)) }),
              let next = closes.map(\.minY).filter({ $0 > close.minY + 60 }).min() else {
            return CGRect(x: element.minX, y: element.minY, width: element.width, height: element.height - 23)
        }
        let width = 2 * (close.maxX - element.midX)
        return CGRect(x: close.maxX - width, y: close.minY, width: width, height: next - close.minY - 39)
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
    var isPastList: Bool { minX > 220 }
}
