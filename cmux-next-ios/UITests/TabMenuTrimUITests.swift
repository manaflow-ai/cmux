import XCTest

/// The tab menus without Panes and Screens, and the Chief row that says where it goes (Aziz,
/// 2026-12-06: "let's remove the Panes and Screens action since their screens look ugly"; Send
/// Message… "could be better reworded … to express that this will take them to chief and
/// reference the tab there"). On the mock `ws-strip` (three panes, so the old menus listed
/// Panes (3)), light and dark, each state a screenshot:
///
/// 1. a web page's ≡ menu (the address row's) and the drawer out of its chip;
/// 2. a terminal's and an agent chat's drawer;
/// 3. a card's long press in the tab grid;
/// 4. the workspace row's long press on Workspaces;
/// 5. Mention in Chief… on the web page: the Chief tab, its message box holding the tab's link.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TabMenuTrimUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class TabMenuTrimUITests: XCTestCase {
    /// The rows this change takes out or renames; none of them may show in any tab menu.
    static let gone = ["Panes", "Screens", "Send Message"]
    static let chiefRow = "Mention in Chief…"

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testTabMenusLight() { walk("light") }
    @MainActor func testTabMenusDark() { walk("dark") }

    @MainActor
    private func walk(_ a: String) {
        XCUIDevice.shared.appearance = a == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", a,
                                "-AppleInterfaceStyle", a == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top", "-devswitch.tabs.pageMenu", "full"]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "\(a): workspace row\n\(app.debugDescription)")

        // 4. The workspace row's menu, on the list: `cmux`'s, whose three tabs leave the menu's own
        // rows on screen (`strip` lists nine tabs first).
        let cmuxRow = app.buttons["workspace.row.ws-cmux"]
        if cmuxRow.waitForExistence(timeout: 5) {
            cmuxRow.press(forDuration: 1.0)
            let rowChief = menuItem(app, Self.chiefRow)
            XCTAssertTrue(rowChief.waitForExistence(timeout: 5), "\(a) row menu: no \(Self.chiefRow)\n\(app.debugDescription)")
            pause(0.8)
            shot(app, "\(a)-4-workspace-row-menu")
            checkGone(app, "\(a) row menu")
            // Away: a tap on the dimmed list closes the menu.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
            XCTAssertTrue(rowChief.waitForNonExistence(timeout: 5), "\(a): the row menu closed")
            pause(1.0)
        }

        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        for _ in 0..<3 where !strip.exists {
            if row.isHittable { row.tap() }
            _ = strip.waitForExistence(timeout: 6)
        }
        XCTAssertTrue(strip.waitForExistence(timeout: 10), "\(a): strip\n\(app.debugDescription)")
        pause(1.5)

        // 2. The drawer out of the chip: agent chat, terminal, web page.
        for (id, kind) in [("t-strip-wellbeing", "agent"), ("t-strip-zsh", "terminal"), ("t-strip-docs", "browser")] {
            guard select(app, id, a) else {
                XCTFail("\(a) \(kind): could not make \(id) the active tab\n\(app.debugDescription)")
                continue
            }
            pause(kind == "browser" ? 3 : 1.2)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
            XCTAssertTrue(waitFor(4) { self.menuItem(app, "Command Palette").exists }, "\(a) \(kind): the drawer opened\n\(app.debugDescription)")
            pause(0.6)
            shot(app, "\(a)-2-\(kind)-drawer")
            // Where Panes, Screens and Send Message… were: Command Palette… and the rows after it.
            let palette = menuItem(app, "Command Palette")
            if palette.exists, !palette.isHittable || palette.frame.maxY > app.frame.height * 0.6 {
                drag(app, from: 0.75, to: max(0.3, 0.75 - (palette.frame.minY - app.frame.height * 0.25) / app.frame.height))
                pause(0.8)
                shot(app, "\(a)-2-\(kind)-drawer-rows")
            }
            XCTAssertTrue(menuItem(app, Self.chiefRow).exists, "\(a) \(kind) drawer: no \(Self.chiefRow)")
            checkGone(app, "\(a) \(kind) drawer")
            let close = app.buttons["tabs.tabDrawer.close"].firstMatch
            if close.exists { close.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap() }
            pause(0.8)
        }

        // 1. The web page's ≡ menu (the address row's).
        let pageMenu = app.buttons["browser.pageMenu"].firstMatch
        if pageMenu.waitForExistence(timeout: 5), pageMenu.isHittable {
            pageMenu.tap()
            XCTAssertTrue(app.buttons["Copy Link"].firstMatch.waitForExistence(timeout: 5), "\(a): the ≡ menu opened\n\(app.debugDescription)")
            pause(0.8)
            shot(app, "\(a)-1-browser-page-menu")
            checkGone(app, "\(a) ≡ menu")
            // The ≡ opens the drawer's card (every row) or, beside the drawer, the web page's short menu,
            // whose tab rows are under More.
            if !menuItem(app, Self.chiefRow).exists {
                let more = app.buttons["More"].firstMatch
                XCTAssertTrue(more.waitForExistence(timeout: 3), "\(a) ≡ menu: no \(Self.chiefRow) and no More\n\(app.debugDescription)")
                more.tap()
                pause(0.6)
                shot(app, "\(a)-1-browser-page-menu-more")
                checkGone(app, "\(a) ≡ menu's More")
            }
            XCTAssertTrue(menuItem(app, Self.chiefRow).waitForExistence(timeout: 3), "\(a) ≡ menu: no \(Self.chiefRow)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.15)).tap()
            pause(0.8)
        } else {
            XCTFail("\(a): no ≡ on the web page's address row\n\(app.debugDescription)")
        }

        // 3. A card's long press in the tab grid.
        let grid = app.buttons["Tabs"].firstMatch
        if grid.waitForExistence(timeout: 5), grid.isHittable {
            grid.tap()
            let card = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'")).firstMatch
            if card.waitForExistence(timeout: 8) {
                pause(1.0)
                card.press(forDuration: 1.0)
                pause(1.0)
                shot(app, "\(a)-3-card-menu")
                checkGone(app, "\(a) card menu")
                // Away: a tap on the dimmed grid beside the menu closes it (the status bar doesn't).
                let rename = menuItem(app, "Rename Tab")
                for spot in [CGVector(dx: 0.85, dy: 0.15), CGVector(dx: 0.9, dy: 0.5)] where rename.exists {
                    app.coordinate(withNormalizedOffset: spot).tap()
                    _ = rename.waitForNonExistence(timeout: 3)
                }
                pause(0.8)
            } else {
                XCTFail("\(a): no card in the tab grid\n\(app.debugDescription)")
            }
            // Back to the strip: Done, by its spot near the trailing edge (while the bar settles its
            // frame can span the New button and the count, whose middle is no button); else the web
            // page's own card.
            let done = app.buttons["tabs.overview.done"].firstMatch
            if done.exists { done.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap() }
            if !strip.waitForExistence(timeout: 5) {
                let docs = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'SwiftUI'")).firstMatch
                if docs.exists { docs.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap() }
                _ = strip.waitForExistence(timeout: 5)
            }
            pause(1.2)
        } else {
            print("CMUX_MENU_TRIM \(a): SKIPPED card menu (no Tabs button)")
        }

        // 5. Mention in Chief… on the web page: Chief opens with the tab's link in its message box.
        guard select(app, "t-strip-docs", a) else {
            XCTFail("\(a): could not get back to the web page\n\(app.debugDescription)")
            return
        }
        pause(1.5)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
        let mention = menuItem(app, Self.chiefRow)
        XCTAssertTrue(mention.waitForExistence(timeout: 5), "\(a): no \(Self.chiefRow) in the web page's drawer\n\(app.debugDescription)")
        guard mention.exists else { return }
        mention.tap()
        let chief = app.tabBars.buttons["Chief"]
        XCTAssertTrue(waitFor(8) { chief.exists && chief.isSelected }, "\(a): \(Self.chiefRow) opens the Chief tab\n\(app.debugDescription)")
        pause(2.0)
        shot(app, "\(a)-5-chief-with-tab-link")
        let linked = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS 'Swift docs' OR label CONTAINS 'Swift docs'")).firstMatch
        XCTAssertTrue(linked.waitForExistence(timeout: 5), "\(a): Chief's message box names the tab (Swift docs)\n\(app.debugDescription)")
        print("CMUX_MENU_TRIM \(a): chief selected=\(chief.isSelected) linked=\(linked.exists)")
    }

    /// None of the removed or renamed rows is on screen.
    @MainActor
    private func checkGone(_ app: XCUIApplication, _ where_: String) {
        for title in Self.gone {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            XCTAssertFalse(row.exists, "\(where_): \(row.label) is still in the menu")
        }
    }

    /// A menu row by the start of its title (a drawer's cell, a UIMenu's item).
    @MainActor
    private func menuItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// Makes `id` the active tab the way a person does: a tap on the chip next to the current one,
    /// toward `id`, pages one tab; up to six pages (ChipTabMenuUITests).
    @MainActor
    private func select(_ app: XCUIApplication, _ id: String, _ a: String) -> Bool {
        let chip = app.buttons["tabs.strip.chip.\(id)"].firstMatch
        let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long"]
        for _ in 0..<6 {
            if chip.exists, chip.isSelected { return true }
            let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
            let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
                .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
            guard let from = active.flatMap({ order.firstIndex(of: $0) }), let to = order.firstIndex(of: id) else { return false }
            let next = app.buttons["tabs.strip.chip.\(order[from + (to > from ? 1 : -1)])"].firstMatch
            guard next.exists else { return false }
            let f = next.frame, s = strip.frame
            let newTab = app.descendants(matching: .any)["tabs.strip.new"]
            let end = min(f.maxX, s.maxX, newTab.exists ? newTab.frame.minX + 10 : .infinity)
            let x = (max(f.minX, s.minX) + end) / 2
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: s.midY)).tap()
            pause(1.0)
        }
        return chip.exists && chip.isSelected
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)))
    }

    @MainActor
    private func waitFor(_ seconds: TimeInterval, _ condition: @MainActor () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            pause(0.25)
        }
        return condition()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "menutrim-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
