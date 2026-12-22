import XCTest

/// The live page in the accessibility tree: the active page's controls are there, on screen and
/// take touches wherever the page rests (at launch, after a zoom to the grid and a card tap back,
/// after landing on another tab); on the settled grid the cards are, and the shrunk page's own
/// controls are not. While the zoom moves the tree is recorded, not asserted (the page is a picture
/// in flight). Each step prints a `TABPAGE_AX` line (windows, cards, the page's controls and their
/// frames) to compare one build's tree with another's.
final class TabPageAccessibilityUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    private var app: XCUIApplication!
    private var screen = CGRect.zero

    private var composer: XCUIElement { app.textViews["terminal.composer.field"] }
    private var tabKey: XCUIElement { app.buttons["terminal.key.tab"] }
    private var terminalKeys: XCUIElementQuery { app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'terminal.key.'")) }
    private var cards: XCUIElementQuery { app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'")) }

    private func onScreen(_ e: XCUIElement) -> Bool { e.exists && screen.contains(e.frame) }

    /// Texts in the page's band (under the bar, over the accessory row), on screen.
    private func pageTexts() -> Int {
        let band = CGRect(x: 0, y: screen.height * 0.2, width: screen.width, height: screen.height * 0.55)
        return app.staticTexts.allElementsBoundByIndex.filter { band.intersects($0.frame) && screen.contains($0.frame) }.count
    }

    @MainActor
    private func record(_ name: String) {
        let windows = app.windows.allElementsBoundByIndex.map { "\($0.identifier)|\($0.frame)" }
        let tree = app.debugDescription
        // Elements wholly off screen (a neighbour page's, a page width to the side), from the dump.
        let frames = tree.matches(of: #/\{\{(-?[\d.]+), (-?[\d.]+)\}, \{([\d.]+), ([\d.]+)\}\}/#).map { m in
            CGRect(x: Double(m.1) ?? 0, y: Double(m.2) ?? 0, width: Double(m.3) ?? 0, height: Double(m.4) ?? 0)
        }
        let offScreen = frames.filter { !$0.isEmpty && !screen.intersects($0) }.count
        print("TABPAGE_AX \(name) windows=\(windows.count) \(windows) cards=\(cards.count) "
            + "hittableCards=\(cards.allElementsBoundByIndex.filter(\.isHittable).count) terminalKeys=\(terminalKeys.count) "
            + "composer=\(composer.exists ? "\(composer.frame)" : "none") tabKey=\(tabKey.exists ? "\(tabKey.frame)" : "none") "
            + "pageTexts=\(pageTexts()) offScreenElements=\(offScreen)")
        let a = XCTAttachment(string: tree)
        a.name = "tabpage-ax-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    /// Opens the grid and taps the card `wanted` accepts; checks the settled grid on the way.
    @MainActor
    private func openGridAndTap(_ wanted: (String) -> Bool, _ step: String) {
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "\(step): the tabs button")
        tabs.tap()
        record("\(step)-flight")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 10), "\(step): the grid's cards\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        record("\(step)-grid")
        // The settled grid: its cards are read, the shrunk page's own controls are not.
        XCTAssertGreaterThan(cards.allElementsBoundByIndex.filter(\.isHittable).count, 0, "\(step): the grid's cards take touches")
        XCTAssertEqual(terminalKeys.count, 0, "\(step): the terminal's keys are not read on the grid")
        XCTAssertFalse(composer.exists, "\(step): the terminal's composer is not read on the grid")
        guard let card = cards.allElementsBoundByIndex.first(where: { $0.isHittable && wanted($0.label) }) else {
            return XCTFail("\(step): the card\n\(app.debugDescription)")
        }
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1.6))
        record("\(step)-landed")
    }

    /// The terminal's page is the one on screen: its composer and keys are read, on screen, and a
    /// tap on the composer brings the keyboard.
    @MainActor
    private func assertTerminalPage(_ step: String, tap: Bool) {
        XCTAssertTrue(composer.waitForExistence(timeout: 10) && onScreen(composer), "\(step): the composer is read, on screen\n\(app.debugDescription)")
        XCTAssertTrue(tabKey.exists && onScreen(tabKey), "\(step): the key row is read, on screen")
        XCTAssertTrue(composer.isHittable, "\(step): the composer takes touches")
        XCTAssertEqual(cards.allElementsBoundByIndex.filter(\.isHittable).count, 0, "\(step): no grid card takes touches over the page")
        guard tap else { return }
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(step): a tap on the composer brings the keyboard\n\(app.debugDescription)")
        record("\(step)-tapped")
    }

    @MainActor
    func testTheLivePageIsReadAndTakesTouchesWhereverItRests() throws {
        app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch.waitForExistence(timeout: 30))
        screen = app.windows.firstMatch.frame
        RunLoop.current.run(until: Date().addingTimeInterval(2))

        // At rest on the terminal.
        record("rest")
        assertTerminalPage("rest", tap: false)

        // To the grid and back to the terminal.
        openGridAndTap({ $0.hasPrefix("zsh") }, "back")
        assertTerminalPage("back", tap: false)

        // To the grid and on to the chat: its page is read on screen, the terminal's is not.
        openGridAndTap({ $0.hasPrefix("Refactor transport layer") }, "chat")
        XCTAssertGreaterThan(pageTexts(), 0, "chat: the chat's page is read on screen\n\(app.debugDescription)")
        XCTAssertFalse(onScreen(composer), "chat: the terminal's composer is not read on screen")
        XCTAssertFalse(terminalKeys.allElementsBoundByIndex.contains { onScreen($0) }, "chat: no terminal key is read on screen")

        // Back on the terminal: its page takes a tap.
        openGridAndTap({ $0.hasPrefix("zsh") }, "terminal")
        assertTerminalPage("terminal", tap: true)
    }
}
