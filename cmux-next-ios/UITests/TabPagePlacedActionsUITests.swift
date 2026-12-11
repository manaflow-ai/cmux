import XCTest

/// `devswitch.tabs.pageInsets` `settled` and `placed` run a tab's page body only when the page's own
/// inputs change (`SettledTabPage`), so a page keeps the context an older run of the tabs screen
/// made, closures included. This walks what a person does on such a page and checks each act lands
/// on the tab on screen, after the things that page no longer follows by itself have changed: the
/// theme (light to dark while the page is up), the keyboard (up for the address field, down again),
/// the tab on screen (act after switching), and the screen's size (landscape and back).
///
/// - the tab's menu out of its chip, on the first page and on one switched to;
/// - a web page's own row: the page menu (`TabsKitContentContext.openPageMenu`) and the address
///   field (`beginAddressEditing`);
/// - Close Tab from a menu closes that tab and no other.
///
/// The same walk runs on today's pages (`follow`) as the control.
///
///     scripts/ios-live/ios-live test test only=none ui=TabPagePlacedActionsUITests video
final class TabPagePlacedActionsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testPlacedPagesAct() { walk("placed") }
    @MainActor func testSettledPagesAct() { walk("settled") }
    @MainActor func testFollowPagesAct() { walk("follow") }
    /// The mode the stored switches pick (a person's flip of "Chat Zero: All Fixes", or none): lane V2.
    @MainActor func testStoredSwitchPagesAct() { walk("stored") }
    /// `devswitch.tabs.pageBuild` `next`: a page's own views come a frame after its tabs screen.
    @MainActor func testPlacedPagesBuiltNextFrameAct() { walk("placed", pageBuild: "next") }

    /// The tabs this walk closed.
    private var closed = Set<String>()

    @MainActor
    private func walk(_ mode: String, pageBuild: String? = nil) {
        // Names the screenshots and messages: "placed", "placed-next".
        let insets = pageBuild.map { "\(mode)-\($0)" } ?? mode
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        // `stored`: no launch environment says the mode; the stored switch alone does (`ZeroArm`).
        if mode != "stored" { app.launchEnvironment["CMUX_MOBILE_TABS_PAGE_INSETS"] = mode }
        // The app follows the system's appearance, so the device's change below is a live theme change.
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "system",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top"]
        if let pageBuild { app.launchArguments += ["-devswitch.tabs.pageBuild", pageBuild] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "\(insets): workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "\(insets): strip\n\(app.debugDescription)")
        pause(1.5)

        // 1. The first page, as it opened: its tab's menu.
        XCTAssertTrue(chip(app, "t-strip-wellbeing").isSelected, "\(insets): the workspace opens on its active tab")
        XCTAssertTrue(openDrawer(app, strip), "\(insets): the first page's tab menu opens\n\(app.debugDescription)")
        XCTAssertTrue(menuItem(app, "Close Tab").exists, "\(insets): the first page's tab menu has Close Tab")
        shot(app, "\(insets)-1-first-page-menu")
        closeDrawer(app)

        // 2. The theme changes under the pages that are up.
        XCUIDevice.shared.appearance = .dark
        pause(1.5)

        // 3. Another tab, then act: the web page's own row.
        guard select(app, "t-strip-docs", insets) else {
            XCTFail("\(insets): could not page to the web page\n\(app.debugDescription)")
            return
        }
        pause(3)
        shot(app, "\(insets)-2-web-page-dark")
        XCTAssertTrue(openPageMenu(app), "\(insets): the web page's own page menu opens after the theme changed\n\(app.debugDescription)")
        shot(app, "\(insets)-3-web-page-menu")
        dismissMenu(app)

        // 4. The keyboard up (the address field, from the page's own search field) and down again.
        let search = app.descendants(matching: .any)["browser.bottomSearch"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "\(insets): the web page's bottom search field\n\(app.debugDescription)")
        let field = app.textFields.matching(NSPredicate(format: "value CONTAINS[c] 'developer.apple.com'")).firstMatch
        if search.exists {
            search.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 5), "\(insets): the bottom search field edits the address of the tab on screen\n\(app.debugDescription)")
            pause(0.8)
            shot(app, "\(insets)-4-address-editing")
            // Go ends the editing (the same address again) and the keyboard leaves.
            if field.exists { field.typeText("\n") }
            XCTAssertTrue(waitFor(5) { !field.exists }, "\(insets): Go ends the address editing")
            pause(1.5)
        }
        XCTAssertTrue(chip(app, "t-strip-docs").isSelected, "\(insets): the web page is still the tab on screen")
        XCTAssertTrue(openPageMenu(app), "\(insets): the page menu opens after the keyboard came and went\n\(app.debugDescription)")
        dismissMenu(app)

        // 5. The screen's size changes and comes back.
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        shot(app, "\(insets)-5-landscape")
        XCUIDevice.shared.orientation = .portrait
        pause(2)
        XCTAssertTrue(strip.waitForExistence(timeout: 5), "\(insets): the strip is back in portrait")

        // 6. Close Tab from the web page's menu closes the web page, and only it.
        let before = chipIDs(app)
        XCTAssertTrue(openPageMenu(app), "\(insets): the page menu opens after the rotation\n\(app.debugDescription)")
        let close = menuItem(app, "Close Tab")
        XCTAssertTrue(close.waitForExistence(timeout: 3), "\(insets): the web page's menu has Close Tab\n\(app.debugDescription)")
        if close.exists {
            reveal(app, close)
            close.tap()
            confirmClose(app)
            XCTAssertTrue(waitFor(6) { !self.chip(app, "t-strip-docs").exists }, "\(insets): Close Tab closes the web page\n\(app.debugDescription)")
            closed.insert("t-strip-docs")
            pause(1.0)
            let after = chipIDs(app)
            print("CMUX_PLACED_ACTIONS \(insets): close web page: before=\(before) after=\(after)")
            for id in ["t-strip-wellbeing", "t-strip-zsh", "t-strip-long"] {
                XCTAssertTrue(chip(app, id).exists || !before.contains(id), "\(insets): closing the web page left \(id) open (chips: \(after))")
            }
            shot(app, "\(insets)-6-web-page-closed")
        }

        // 7. A chat switched to, then its tab's menu: Close Tab closes that chat.
        guard select(app, "t-strip-greeting", insets) else {
            XCTFail("\(insets): could not page to the chat\n\(app.debugDescription)")
            return
        }
        pause(1.2)
        XCTAssertTrue(openDrawer(app, strip), "\(insets): the chat's tab menu opens after the switch\n\(app.debugDescription)")
        let closeChat = menuItem(app, "Close Tab")
        if closeChat.waitForExistence(timeout: 3) {
            reveal(app, closeChat)
            shot(app, "\(insets)-7-chat-menu")
            closeChat.tap()
            confirmClose(app)
            XCTAssertTrue(waitFor(6) { !self.chip(app, "t-strip-greeting").exists }, "\(insets): Close Tab closes the chat on screen\n\(app.debugDescription)")
            pause(1.0)
            let after = chipIDs(app)
            print("CMUX_PLACED_ACTIONS \(insets): close chat: after=\(after)")
            XCTAssertTrue(chip(app, "t-strip-wellbeing").exists, "\(insets): closing the chat on screen left the first chat open (chips: \(after))")
            XCTAssertTrue(chip(app, "t-strip-ho").exists, "\(insets): closing the chat on screen left its neighbour open (chips: \(after))")
            shot(app, "\(insets)-8-chat-closed")
        } else {
            XCTFail("\(insets): the chat's tab menu has no Close Tab\n\(app.debugDescription)")
        }
    }

    // MARK: Steps

    @MainActor
    private func chip(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.buttons["tabs.strip.chip.\(id)"].firstMatch }

    @MainActor
    private func chipIDs(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    /// The active chip's tap: the tab's menu, the drawer out of the chip.
    @MainActor
    private func openDrawer(_ app: XCUIApplication, _ strip: XCUIElement) -> Bool {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
        return app.buttons["tabs.tabDrawer.close"].firstMatch.waitForExistence(timeout: 4)
    }

    @MainActor
    private func closeDrawer(_ app: XCUIApplication) {
        let close = app.buttons["tabs.tabDrawer.close"].firstMatch
        if close.exists { close.tap() }
        _ = close.waitForNonExistence(timeout: 3)
        pause(0.6)
    }

    /// The web page's own ≡ (its address row's): the page menu, or with the strip the tab's drawer.
    @MainActor
    private func openPageMenu(_ app: XCUIApplication) -> Bool {
        let button = app.buttons["browser.pageMenu"].firstMatch
        guard button.waitForExistence(timeout: 5), button.isHittable else { return false }
        button.tap()
        return waitFor(5) { self.menuItem(app, "Close Tab").exists || self.menuItem(app, "Copy Link").exists }
    }

    @MainActor
    private func dismissMenu(_ app: XCUIApplication) {
        let drawer = app.buttons["tabs.tabDrawer.close"].firstMatch
        if drawer.exists { drawer.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.15)).tap() }
        _ = waitFor(3) { !self.menuItem(app, "Copy Link").exists && !drawer.exists }
        pause(0.8)
    }

    /// A row under the fold of a long menu: drag the menu up until it can be tapped.
    @MainActor
    private func reveal(_ app: XCUIApplication, _ row: XCUIElement) {
        for _ in 0..<4 where !row.isHittable || row.frame.maxY > app.frame.height * 0.92 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(
                forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)))
            pause(0.6)
        }
    }

    /// A tab with a running program asks first.
    @MainActor
    private func confirmClose(_ app: XCUIApplication) {
        let alert = app.alerts.firstMatch
        guard alert.waitForExistence(timeout: 1.5) else { return }
        let close = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Close'")).firstMatch
        if close.exists { close.tap() }
    }

    /// Makes `id` the active tab the way a person does: a tap on the chip next to the current one,
    /// toward `id`, pages one tab; up to six pages.
    @MainActor
    private func select(_ app: XCUIApplication, _ id: String, _ a: String) -> Bool {
        let target = chip(app, id)
        let all = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long"]
        for _ in 0..<6 {
            if target.exists, target.isSelected { return true }
            // The tabs still open, in the pane's order (the strip only has the chips near the active one,
            // so the test keeps its own list of what it closed).
            let order = all.filter { !closed.contains($0) }
            let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
            let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
                .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
            guard let from = active.flatMap({ order.firstIndex(of: $0) }), let to = order.firstIndex(of: id), from != to else { return false }
            let next = chip(app, order[from + (to > from ? 1 : -1)])
            guard next.exists else { return false }
            let f = next.frame, s = strip.frame
            let newTab = app.descendants(matching: .any)["tabs.strip.new"]
            let end = min(f.maxX, s.maxX, newTab.exists ? newTab.frame.minX + 10 : .infinity)
            let x = (max(f.minX, s.minX) + end) / 2
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: s.midY)).tap()
            pause(1.0)
            print("CMUX_PLACED_ACTIONS \(a) page tap toward \(id) at \(Int(x)): strip=\(strip.value as? String ?? "-")")
        }
        return target.exists && target.isSelected
    }

    /// A menu row by the start of its title (a drawer's cell, a page menu's row).
    @MainActor
    private func menuItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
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
        a.name = "placedactions-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
