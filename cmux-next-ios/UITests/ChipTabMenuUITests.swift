import XCTest

/// A tap on the active tab's chip in the top bar opens that tab's menu, a native menu, for every tab
/// kind; on a web page it never opens the address field (Aziz, 2026-12-03: "on browser view on iOS,
/// clicking the tab item of the browser in the top toolbar shouldn't open the omnibar; it should show
/// the context menu for the tab"). Each tab is reached the way a person does it: a tap on the chip next
/// to the current one pages to it, and a second tap, on the now current chip, opens its menu. With the
/// quick slide on (the DEV default), whose hold is live from touch-down, those taps once did nothing
/// (DEV 40f58042: "Tapping a tab in the horizontal paged scroll doesn't give me a context menu").
/// Light and dark, each state a screenshot:
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=ChipTabMenuUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class ChipTabMenuUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testChipMenuLight() { walk("light") }
    @MainActor func testChipMenuDark() { walk("dark") }
    /// With the quick slide off (no hold on the strip), the same taps.
    @MainActor func testChipMenuQuickSlideOff() { walk("light", quickSlide: "off") }
    /// The drawer turned sideways: a readable width, centered on the chip, clear of the notch.
    @MainActor func testChipMenuLandscape() { walk("dark", landscape: true) }

    /// The mock `ws-strip`'s first pane: agents, a terminal and a web page.
    static let kinds: [(id: String, kind: String)] = [
        ("t-strip-wellbeing", "agent"), ("t-strip-zsh", "terminal"), ("t-strip-docs", "browser"),
    ]

    @MainActor
    private func walk(_ appearance: String, quickSlide: String? = nil, landscape: Bool = false) {
        // Names the screenshots and messages: "light", "dark", "light-quick-off", "dark-landscape".
        let a = quickSlide.map { "\(appearance)-quick-\($0)" } ?? (landscape ? "\(appearance)-landscape" : appearance)
        XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top"]
        if let quickSlide { app.launchArguments += ["-devswitch.tabs.quickSlide", quickSlide] }
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)

        for (id, kind) in Self.kinds {
            guard select(app, id, a) else {
                XCTFail("\(a) \(kind): could not make \(id) the active tab\n\(app.debugDescription)")
                continue
            }
            pause(kind == "browser" ? 3 : 1.2)
            shot(app, "\(a)-\(kind)-1-page")
            let chip = app.buttons["tabs.strip.chip.\(id)"].firstMatch
            XCTAssertTrue(chip.isSelected, "\(a) \(kind): \(id) is the active chip")
            // The chip sits in the middle of the screen once active.
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
            // The tab's drawer, a card growing out of the chip. Every kind's menu has the tab's
            // own rows (Command Palette…, Panes, Copy Tab ID…); a long menu scrolls, so its last rows
            // (Close Tab) are not loaded and are no check. The app's hidden Command Palette key has
            // no size.
            let opened = waitFor(4) { self.menuRow(app) != nil }
            // The strip's trace says the tap ran ("menu tap").
            print("CMUX_CHIP_MENU \(a) \(kind): after tap strip=\(strip.value as? String ?? "-") rows=\(menuRows(app))")
            XCTAssertTrue(opened, "\(a) \(kind): the tab's menu opened (strip: \(strip.value as? String ?? "-"))\n\(app.debugDescription)")
            // The drawer with its close button and the tab's name, not a native menu.
            XCTAssertTrue((strip.value as? String ?? "").hasPrefix("menu tap"), "\(a) \(kind): the chip tap ran (strip: \(strip.value as? String ?? "-"))")
            XCTAssertTrue(app.buttons["tabs.pageMenu.close"].firstMatch.waitForExistence(timeout: 2), "\(a) \(kind): the drawer has its close button")
            // Never the address field.
            XCTAssertFalse(app.keyboards.firstMatch.exists, "\(a) \(kind): the tap opened no address field (keyboard)")
            XCTAssertFalse(app.textFields.matching(NSPredicate(format: "value CONTAINS[c] 'developer.apple.com'")).firstMatch.exists,
                           "\(a) \(kind): the tap opened no address field")
            print("CMUX_CHIP_MENU \(a) \(kind): menu=\(menuRow(app) != nil) keyboard=\(app.keyboards.firstMatch.exists) strip=\(strip.value as? String ?? "-")")
            pause(0.6)
            shot(app, "\(a)-\(kind)-2-menu")
            // Away: a tap outside the menu closes it and the page is as it was.
            // Above the card, under the status bar (a tap in the status bar itself never reaches the
            // app): a tall menu fills the screen below it. Landscape has no status bar.
            let above: CGFloat = landscape ? 0.01 : 68 / app.frame.height
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: above)).tap()
            pause(0.8)
            XCTAssertTrue(waitFor(3) { self.menuRow(app) == nil }, "\(a) \(kind): a tap outside closes the menu")
            // Open again and close with its own close button.
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
            XCTAssertTrue(app.buttons["tabs.pageMenu.close"].firstMatch.waitForExistence(timeout: 3), "\(a) \(kind): reopened")
            pause(0.5)
            app.buttons["tabs.pageMenu.close"].firstMatch.tap()
            XCTAssertTrue(waitFor(3) { self.menuRow(app) == nil }, "\(a) \(kind): the close button closes the drawer")
        }

        // The web page's own search field (bottom) still opens the address editor.
        if select(app, "t-strip-docs", a) {
            let search = app.descendants(matching: .any)["browser.bottomSearch"].firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5), "\(a): the web page's bottom search field\n\(app.debugDescription)")
            if search.exists {
                search.tap()
                // The address field opens with the page's URL (a simulator with a hardware keyboard shows no software one).
                let field = app.textFields.matching(NSPredicate(format: "value CONTAINS[c] 'developer.apple.com'")).firstMatch
                XCTAssertTrue(field.waitForExistence(timeout: 5), "\(a): the bottom search field edits the address\n\(app.debugDescription)")
                pause(0.8)
                shot(app, "\(a)-browser-3-bottom-search")
            }
        }
    }

    /// Makes `id` the active tab the way a person does: a tap on the chip next to the current one,
    /// toward `id`, pages one tab (the strip's trace: "tap N from M"); up to six pages.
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
            // The middle of its visible part: a neighbor sits partly under the strip's edge fade, and
            // right of the middle it shows left of the New Tab chip held at the trailing edge (from
            // 12 pt into that chip, a tap is New Tab's).
            let f = next.frame, s = strip.frame
            let newTab = app.descendants(matching: .any)["tabs.strip.new"]
            let end = min(f.maxX, s.maxX, newTab.exists ? newTab.frame.minX + 10 : .infinity)
            let x = (max(f.minX, s.minX) + end) / 2
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: s.midY)).tap()
            pause(1.0)
            let trace = strip.value as? String ?? "-"
            print("CMUX_CHIP_MENU \(a) page tap toward \(id) at \(Int(x)): strip=\(trace)")
            XCTAssertTrue(trace.hasPrefix("tap "), "\(a): a tap on the chip next to the current one pages to it (strip: \(trace))")
        }
        return chip.exists && chip.isSelected
    }

    /// The tab menu's Command Palette… row, if the menu is up.
    @MainActor
    private func menuRow(_ app: XCUIApplication) -> XCUIElement? {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Command Palette'")).allElementsBoundByIndex
            .first { $0.exists && $0.frame.width > 100 }
    }

    /// The first rows of the open menu (its cells), for the log.
    @MainActor
    private func menuRows(_ app: XCUIApplication) -> String {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.pageMenu.'")).allElementsBoundByIndex.prefix(6).map(\.label).joined(separator: " | ")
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
        a.name = "chipmenu-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
