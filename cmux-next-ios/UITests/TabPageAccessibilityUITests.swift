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

    @MainActor
    private func onScreen(_ e: XCUIElement) -> Bool { e.exists && screen.contains(e.frame) }

    /// The tree as one snapshot, flattened in order: one query of the app, so a page that changes
    /// while it is read (a streaming chat) cannot fail the read.
    @MainActor
    private func flat() -> [XCUIElementSnapshot] {
        guard let root = try? app.snapshot() else { return [] }
        var out: [XCUIElementSnapshot] = []
        func walk(_ e: XCUIElementSnapshot) { out.append(e); e.children.forEach(walk) }
        walk(root)
        return out
    }

    /// Texts in the page's band (under the bar, over the accessory row), on screen.
    @MainActor
    private func pageTexts() -> Int {
        let band = CGRect(x: 0, y: screen.height * 0.2, width: screen.width, height: screen.height * 0.55)
        return flat().filter { $0.elementType == .staticText && band.intersects($0.frame) && screen.contains($0.frame) }.count
    }

    @MainActor
    private func record(_ name: String) {
        let all = flat()
        let windows = all.filter { $0.elementType == .window }.map { "\($0.identifier)|\($0.frame)" }
        // Elements wholly off screen (a neighbour page's, a page width to the side).
        let offScreen = all.filter { !$0.frame.isEmpty && !screen.intersects($0.frame) }.count
        let field = all.first { $0.identifier == "terminal.composer.field" }
        // What lies over the composer's centre after it in the tree (what a hit test there may meet).
        var over: [String] = []
        if let field, let i = all.firstIndex(where: { $0.identifier == "terminal.composer.field" }) {
            let c = CGPoint(x: field.frame.midX, y: field.frame.midY)
            over = all[(i + 1)...].filter { $0.frame.contains(c) }.map { "\($0.elementType.rawValue):\($0.identifier):\($0.label):\($0.frame)" }
        }
        let line = "TABPAGE_AX \(name) windows=\(windows.count) \(windows) "
            + "cards=\(all.filter { $0.elementType == .button && $0.label.hasSuffix(", tab") }.count) "
            + "terminalKeys=\(all.filter { $0.identifier.hasPrefix("terminal.key.") }.count) "
            + "composer=\(field.map { "\($0.frame)" } ?? "none") "
            + "tabKey=\(all.first { $0.identifier == "terminal.key.tab" }.map { "\($0.frame)" } ?? "none") "
            + "pageTexts=\(pageTexts()) offScreenElements=\(offScreen) overComposer=\(over)"
        print(line)
        let a = XCTAttachment(string: line + "\n\n" + app.debugDescription)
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
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(step): a tap on the composer brings the keyboard\n\(app.debugDescription)")
        record("\(step)-tapped")
    }

    /// At launch, before any zoom: a tap on the page's composer brings the keyboard (the page takes
    /// touches, whatever the accessibility hit test says of it).
    @MainActor
    func testTheRestingPageTakesATap() throws {
        app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()
        screen = app.windows.firstMatch.frame
        XCTAssertTrue(composer.waitForExistence(timeout: 30) && onScreen(composer), "rest: the composer is read, on screen\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        record("rest-only")
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "rest: a tap on the composer brings the keyboard\n\(app.debugDescription)")
        record("rest-only-tapped")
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
        XCTAssertFalse(flat().contains { $0.identifier.hasPrefix("terminal.") && screen.intersects($0.frame) },
                       "chat: none of the terminal's controls is read on screen")

        // Back on the terminal: its page takes a tap.
        openGridAndTap({ $0.hasPrefix("zsh") }, "terminal")
        assertTerminalPage("terminal", tap: true)
    }
}
