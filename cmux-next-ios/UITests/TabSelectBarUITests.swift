import XCTest

/// The tab grid's Select Tabs mode: its top row never draws one thing over another, and each
/// card says plainly whether it is selected.
///
/// What broke (2026-12-15, the Safari-style layout on an iPhone): the mode's Close and More sat at
/// fixed points of the bar's row while the bar still drew the workspace's title and its Mac line
/// in the middle, so the Mac line ran through More; the count was a pill at a fixed point over
/// the first row of cards, mostly hidden by the open tab's card; and that card, drawn by the live
/// page above the grid, kept its close button and showed no mark.
///
/// The bar's test reads the row's buttons and texts (the navigation bar's own, the mode's
/// controls, the count) and fails when two of them share a point, when one leaves the screen, or
/// when the count is not in the row. It runs with a three-letter workspace name and a
/// sixty-character one, at the default text size and the largest accessibility size, dark and
/// light, and right to left.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TabSelectBarUITests --artifact artifacts/ios-sim/evidence.zip
final class TabSelectBarUITests: XCTestCase {
    override func setUp() {
        // Every case is checked and pictured, also after one fails.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    private static let shortTitle = "Ops"
    private static let longTitle = "Release checklist and planning notes for the fall milestones"
    private static let largestText = "UICTContentSizeCategoryAccessibilityXXXL"

    private struct Case {
        var appearance = "dark"
        var title = TabSelectBarUITests.shortTitle
        var textSize: String?
        var rightToLeft = false

        var name: String {
            [appearance, textSize == nil ? "default" : "ax5", title.count > 10 ? "long" : "short", rightToLeft ? "rtl" : nil]
                .compactMap { $0 }.joined(separator: "-")
        }
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The mock workspace's grid, with the Safari-style layout.
    @MainActor
    private func openGrid(_ c: Case) -> XCUIApplication? {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TITLE"] = c.title
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", c.appearance, "-cmuxMobile.settings.horizontalTabs", "<false/>"]
        if let size = c.textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", size] }
        if c.rightToLeft { app.launchArguments += ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"] }
        app.launch()
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else {
            XCTFail("\(c.name): the Workspaces list\n\(app.debugDescription)")
            return nil
        }
        row.tap()
        let tabs = app.buttons["workspace.tabs"]
        guard tabs.waitForExistence(timeout: 20) else {
            XCTFail("\(c.name): the workspace's page\n\(app.debugDescription)")
            return nil
        }
        pause(1.0)
        tabs.tap()
        guard app.buttons["tabs.overview.more"].waitForExistence(timeout: 10) else {
            XCTFail("\(c.name): the grid\n\(app.debugDescription)")
            return nil
        }
        pause(1.2)
        return app
    }

    // MARK: Reading the screen

    /// One element of the app's accessibility tree, with where it sits in the tree.
    private struct Item {
        var kind: XCUIElement.ElementType
        var label: String
        var identifier: String
        var frame: CGRect
        var selected: Bool
        var enabled: Bool
        var value: String
        /// Inside the system's navigation bar.
        var inNavigationBar: Bool
        /// Child indices from the root: an element and what it holds share their pixels.
        var path: [Int]

        var isText: Bool { kind == .staticText }
        var name: String { "\(isText ? "text" : "button") “\(label)”\(identifier.isEmpty ? "" : " [\(identifier)]") \(frame.integral)" }
        func holds(_ other: Item) -> Bool { other.path.count > path.count && Array(other.path.prefix(path.count)) == path }
    }

    private struct Screen {
        var items: [Item]
        var bounds: CGRect
        /// The bottom of the bar's row: the navigation bar's, which the grid's top row shares.
        var rowMaxY: CGFloat
    }

    /// Every button and text on screen, from one snapshot of the tree.
    @MainActor
    private func read(_ app: XCUIApplication) -> Screen {
        var found: [Item] = []
        var rowMaxY: CGFloat = 0
        func walk(_ node: any XCUIElementSnapshot, _ path: [Int], _ inBar: Bool) {
            let inBar = inBar || node.elementType == .navigationBar
            if node.elementType == .navigationBar { rowMaxY = max(rowMaxY, node.frame.maxY) }
            if [.button, .staticText, .menuButton, .popUpButton].contains(node.elementType), !node.frame.isEmpty {
                found.append(Item(kind: node.elementType, label: node.label, identifier: node.identifier, frame: node.frame,
                                  selected: node.isSelected, enabled: node.isEnabled, value: (node.value as? String) ?? "",
                                  inNavigationBar: inBar, path: path))
            }
            for (i, child) in node.children.enumerated() { walk(child, path + [i], inBar) }
        }
        if let root = try? app.snapshot() { walk(root, [], false) }
        let bounds = app.windows.firstMatch.frame
        // No navigation bar in the tree: the row under the status bar (54 pt on every iPhone).
        if rowMaxY <= 0 { rowMaxY = found.first { $0.identifier == "tabs.select.done" || $0.label == "Done" }.map { $0.frame.maxY + 2 } ?? 120 }
        return Screen(items: found, bounds: bounds, rowMaxY: rowMaxY)
    }

    /// The grid's cards, in reading order.
    private func cards(_ items: [Item]) -> [Item] {
        items.filter { !$0.isText && $0.label.hasSuffix(", tab") }
            .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    }

    private static let count = try! NSRegularExpression(pattern: "^[0-9]+ selected$", options: .caseInsensitive)

    /// The texts that say how many tabs are selected ("3 Selected"; "Select Tabs" with none), wherever they are.
    private func counts(_ items: [Item]) -> [Item] {
        items.filter { item in
            guard item.isText else { return false }
            let range = NSRange(item.label.startIndex..., in: item.label)
            return item.label == "Select Tabs" || Self.count.firstMatch(in: item.label, range: range) != nil
        }
    }

    /// What the bar's row shows: everything in the system's navigation bar (Back, the workspace's
    /// title and its Mac line, More), the mode's own controls and title, and the count. Found by
    /// what they are, not by where: a card's page has texts of its own that lie, clipped, above its card.
    private func bar(_ screen: Screen) -> [Item] {
        let counts = Set(counts(screen.items).map(\.path))
        return screen.items.filter { item in
            guard !item.label.trimmingCharacters(in: .whitespaces).isEmpty || !item.identifier.isEmpty else { return false }
            if item.inNavigationBar { return true }
            if item.identifier.hasPrefix("tabs.select.") || ["tabs.overview.more", "workspace.grid.title"].contains(item.identifier) { return true }
            // Known only by its label: in the row's band and on the screen (a page scrolled away
            // above its card keeps its own buttons in the tree, far off the screen).
            guard item.frame.midY <= screen.rowMaxY, screen.bounds.intersects(item.frame) else { return false }
            return counts.contains(item.path) || (!item.isText && ["Close", "More", "Done"].contains(item.label))
        }
    }

    /// No two of the bar's elements share a point, and each is wholly on screen.
    private func checkNoOverlap(_ bar: [Item], _ screen: Screen, _ name: String) {
        for (i, a) in bar.enumerated() {
            XCTAssertTrue(screen.bounds.contains(a.frame), "\(name): \(a.name) is not wholly on the screen \(screen.bounds.integral)")
            for b in bar[(i + 1)...] where !a.holds(b) && !b.holds(a) {
                let shared = a.frame.intersection(b.frame)
                XCTAssertTrue(shared.isNull || shared.width < 0.5 || shared.height < 0.5,
                              "\(name): the bar draws \(a.name) over \(b.name) (they share \(shared.integral))")
            }
        }
    }

    /// The bar's row in Select Tabs: no two of its buttons and texts share a point, each is on
    /// screen, and the count is one of them and reads as expected.
    @MainActor
    private func checkBar(_ app: XCUIApplication, _ c: Case, selected: Int) {
        let screen = read(app)
        let name = "\(c.name), \(selected) selected"
        let bar = bar(screen)
        checkNoOverlap(bar, screen, name)
        // The count is in the bar's row, whole, and nothing of it is over the cards.
        let expected = selected == 0 ? "Select Tabs" : "\(selected) Selected"
        let counts = counts(screen.items)
        XCTAssertEqual(counts.map(\.label), [expected], "\(name): the count on screen")
        for count in counts {
            XCTAssertTrue(count.frame.maxY <= screen.rowMaxY,
                          "\(name): \(count.name) is not in the bar's row (which ends at \(screen.rowMaxY)): it is over the cards")
            XCTAssertTrue(screen.bounds.contains(count.frame), "\(name): \(count.name) is not wholly on the screen")
        }
        // Close and Done are in the row; Close takes a tap only with a tab selected.
        let close = bar.first { !$0.isText && ($0.identifier == "tabs.select.close" || $0.label == "Close") }
        let done = bar.first { !$0.isText && ($0.identifier == "tabs.select.done" || $0.label == "Done") }
        XCTAssertNotNil(close, "\(name): Close in the bar: \(bar.map(\.name))")
        XCTAssertNotNil(done, "\(name): Done in the bar: \(bar.map(\.name))")
        if let close { XCTAssertEqual(close.enabled, selected > 0, "\(name): Close is enabled only with a tab selected") }
        // The workspace's own title is not in the row while selecting.
        XCTAssertEqual(bar.filter { $0.identifier == "workspace.grid.title" }.map(\.name), [],
                       "\(name): the workspace's title stays in the bar while selecting")
    }

    /// The cards in Select Tabs: none has a close button, and each says whether it is selected.
    @MainActor
    private func checkCards(_ app: XCUIApplication, _ c: Case, selected: Set<String>) {
        let screen = read(app)
        let name = "\(c.name), \(selected.count) selected"
        let cards = cards(screen.items)
        XCTAssertGreaterThanOrEqual(cards.count, 4, "\(name): the grid's cards")
        for card in cards {
            let wanted = selected.contains(card.label)
            XCTAssertEqual(card.selected, wanted, "\(name): \(card.name) reads as \(card.selected ? "selected" : "not selected")")
            XCTAssertEqual(card.value, wanted ? "Selected" : "Not Selected", "\(name): what VoiceOver reads on \(card.name)")
        }
        // A close button on a card (the open tab's reads "Close <its title>") is a second control
        // in the mark's corner.
        let closes = screen.items.filter { item in
            !item.isText && item.frame.midY > screen.rowMaxY && (item.label == "Close" || item.label.hasPrefix("Close "))
        }
        XCTAssertEqual(closes.map(\.name), [], "\(name): a card keeps its close button while selecting")
    }

    /// Long press a card, then Select Tabs: the mode starts with that card selected.
    @MainActor
    private func beginSelecting(_ app: XCUIApplication, card label: String, _ c: Case) -> Bool {
        let card = app.buttons[label].firstMatch
        guard card.waitForExistence(timeout: 5) else {
            XCTFail("\(c.name): the card \(label)\n\(app.debugDescription)")
            return false
        }
        card.press(forDuration: 0.9)
        let select = app.buttons["Select Tabs"].firstMatch
        // At the largest text sizes the menu scrolls, and a row past its end is not in the tree
        // yet. Each move costs a minute there (the app does not come to rest with that menu up,
        // and the runner waits for it before and after every event), so: as few as it takes. The
        // tap scrolls the row into view itself.
        var scrolls = 0
        while !select.waitForExistence(timeout: scrolls == 0 ? 5 : 2), scrolls < 3 {
            app.swipeUp(velocity: .slow)
            scrolls += 1
        }
        guard select.exists else {
            XCTFail("\(c.name): Select Tabs in the card's menu\n\(app.debugDescription)")
            return false
        }
        select.tap()
        pause(1.4)
        return true
    }

    @MainActor
    private func tapCard(_ app: XCUIApplication, _ label: String) {
        // A point inside the card's page, away from its corner (the mark's, or a close button's).
        app.buttons[label].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.45)).tap()
        pause(0.7)
    }

    /// One launch: the mode with one tab selected, with none, then with three.
    @MainActor
    private func run(_ c: Case) {
        guard let app = openGrid(c) else { return }
        defer { app.terminate() }
        let labels = cards(read(app).items).map(\.label)
        guard labels.count >= 4 else {
            XCTFail("\(c.name): the grid shows \(labels)")
            return
        }
        shot(app, "grid-\(c.name)")
        // The second card: the first is the open tab's, drawn by the live page until the mode starts.
        guard beginSelecting(app, card: labels[1], c) else {
            shot(app, "select-\(c.name)-not-entered")
            return
        }
        shot(app, "select-\(c.name)-1")
        checkBar(app, c, selected: 1)
        checkCards(app, c, selected: [labels[1]])
        tapCard(app, labels[1])
        shot(app, "select-\(c.name)-0")
        checkBar(app, c, selected: 0)
        checkCards(app, c, selected: [])
        for label in labels.prefix(3) { tapCard(app, label) }
        shot(app, "select-\(c.name)-3")
        checkBar(app, c, selected: 3)
        checkCards(app, c, selected: Set(labels.prefix(3)))
    }

    /// Dark: a short and a long workspace name, at the default and the largest text size.
    @MainActor
    func testTheBarNeverOverlapsDark() throws {
        XCTAssertEqual(Self.longTitle.count, 60)
        for title in [Self.shortTitle, Self.longTitle] {
            for size in [nil, Self.largestText] { run(Case(appearance: "dark", title: title, textSize: size)) }
        }
    }

    /// Light: the same four.
    @MainActor
    func testTheBarNeverOverlapsLight() throws {
        for title in [Self.shortTitle, Self.longTitle] {
            for size in [nil, Self.largestText] { run(Case(appearance: "light", title: title, textSize: size)) }
        }
    }

    /// Diagnosis only: light, the largest text, the short name, five launches in a row.
    @MainActor
    func testLightLargestShortFiveTimes() throws {
        for _ in 0..<5 { run(Case(appearance: "light", title: Self.shortTitle, textSize: Self.largestText)) }
    }

    /// Right to left, with the long name: the row is mirrored and still shares no point.
    @MainActor
    func testTheBarNeverOverlapsRightToLeft() throws {
        run(Case(appearance: "dark", title: Self.longTitle, rightToLeft: true))
    }

    /// Into the mode, three more cards, one back, then Done: the bar is the workspace's again
    /// (Back, its title, More), no card is marked, and the cards have their close buttons back.
    @MainActor
    func testDoneRestoresTheBar() throws {
        let c = Case(title: Self.longTitle)
        guard let app = openGrid(c) else { return }
        let labels = cards(read(app).items).map(\.label)
        guard labels.count >= 4, beginSelecting(app, card: labels[1], c) else { return XCTFail("the grid shows \(labels)") }
        for label in [labels[0], labels[2], labels[3]] { tapCard(app, label) }
        shot(app, "tour-4-selected")
        tapCard(app, labels[2])
        shot(app, "tour-3-selected")
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Done in the bar\n\(app.debugDescription)")
        guard done.exists else { return }
        done.tap()
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForExistence(timeout: 5), "More is back\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "after-done")
        let screen = read(app)
        let bar = bar(screen)
        XCTAssertTrue(bar.contains { $0.identifier == "workspace.grid.title" && $0.label == Self.longTitle }, "the workspace's title is back: \(bar.map(\.name))")
        XCTAssertTrue(bar.contains { $0.inNavigationBar && !$0.isText && $0.identifier != "tabs.overview.more" }, "Back is back: \(bar.map(\.name))")
        XCTAssertEqual(counts(screen.items).map(\.label), [], "no count outside the mode")
        XCTAssertEqual(bar.filter { $0.identifier.hasPrefix("tabs.select.") }.map(\.name), [], "none of the mode's controls stays")
        XCTAssertEqual(cards(screen.items).filter(\.selected).map(\.label), [], "no card stays selected")
        XCTAssertFalse(screen.items.filter { !$0.isText && $0.frame.midY > screen.rowMaxY && ($0.label == "Close" || $0.label.hasPrefix("Close ")) }.isEmpty,
                       "the cards have their close buttons back")
        // The bar is whole outside the mode too: the long title truncates between Back and More.
        checkNoOverlap(bar, screen, "after Done")
    }
}
