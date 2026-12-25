import XCTest

/// `shell.toolbarPlacement` (Settings › Developer › Switches): one toolbar at the top, or the bottom
/// thumb row. Aziz, 2026-12-03: "move the toolbar to the top since a lot of tasks like the
/// horizontal tabs rely on it". Every surface the placement moves, in both placements, light and
/// dark, at the default and the largest text size, each a screenshot (the artifact's attachments;
/// run with `video` for the whole walk, and `device=` for another phone size):
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=ToolbarPlacementUITests --arg video --artifact artifacts/ios-sim/evidence.zip
///
/// What it checks as it goes: in both placements the grid keeps Safari's bottom bar ((+), "N Tabs",
/// Done) with More in its top row (Aziz, 2026-12-04: the + "should remain in the bottom left"), the
/// page's dock sits under Back (top) or on the bottom edge (bottom), and the page's Back stays on
/// screen above the keyboard. Mock data: `ws-strip`
/// (`CMUX_MOBILE_MOCK_STRIP=1`, horizontal tabs on) where the build has it, else `ws-cmux`; the
/// page-history dock from the tab-history gallery.
final class ToolbarPlacementUITests: XCTestCase {
    override func setUp() {
        // Every state is a screenshot: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testA_TopLight() { walk(placement: "top", appearance: "light", largest: false) }
    @MainActor func testB_TopDark() { walk(placement: "top", appearance: "dark", largest: false) }
    @MainActor func testC_BottomLight() { walk(placement: "bottom", appearance: "light", largest: false) }
    @MainActor func testD_BottomDark() { walk(placement: "bottom", appearance: "dark", largest: false) }
    @MainActor func testE_TopLargestText() { walk(placement: "top", appearance: "dark", largest: true) }
    @MainActor func testF_BottomLargestText() { walk(placement: "bottom", appearance: "light", largest: true) }
    @MainActor func testG_TopLargestTextLight() { walk(placement: "top", appearance: "light", largest: true) }
    @MainActor func testH_BottomLargestTextDark() { walk(placement: "bottom", appearance: "dark", largest: true) }

    /// The page's ‹ › dock on a web page with history, in each placement and appearance.
    @MainActor func testI_DockTopLight() { dock(placement: "top", appearance: "light") }
    @MainActor func testJ_DockTopDark() { dock(placement: "top", appearance: "dark") }
    @MainActor func testK_DockBottomLight() { dock(placement: "bottom", appearance: "light") }
    @MainActor func testL_DockBottomDark() { dock(placement: "bottom", appearance: "dark") }

    /// Flipped live on an open grid, no relaunch: the grid's bottom bar stays where it is in both.
    /// No placement launch argument here (it would shadow the stored switch), and the link goes through
    /// the system to the running app: `XCUIApplication.open` relaunches it, back on the Workspaces list.
    @MainActor func testM_LiveFlip() {
        let app = open(placement: nil, appearance: "light", largest: false)
        defer { app.terminate() }
        flip(app, to: "top")
        openGrid(app)
        assertGridControls(app, "before the flip")
        shot(app, "flip-0-top")
        flip(app, to: "bottom")
        // Still on the grid: a relaunch would land on the Workspaces list.
        XCTAssertTrue(app.staticTexts["workspace.grid.title"].exists, "bottom: still on the grid (no relaunch)\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "flip-1-bottom")
        assertGridControls(app, "after the flip to bottom")
        flip(app, to: "top")
        pause(1.0)
        shot(app, "flip-2-top")
        assertGridControls(app, "after the flip back to top")
    }

    /// Sets `shell.toolbarPlacement` with its `cmux-dev://switch` link in the running app (same process).
    @MainActor
    private func flip(_ app: XCUIApplication, to placement: String) {
        XCUIDevice.shared.system.open(URL(string: "cmux-dev://switch?name=shell.toolbarPlacement&value=\(placement)")!)
        // A system "Open in cmux?" confirmation, where the OS asks.
        let open = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if open.waitForExistence(timeout: 2) { open.tap() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "back in the app after the link")
        pause(0.8)
    }

    // MARK: The walk

    @MainActor
    private func walk(placement: String, appearance: String, largest: Bool) {
        let p = "\(placement)-\(appearance)\(largest ? "-ax5" : "")"
        var app = open(placement: placement, appearance: appearance, largest: largest)

        // The agent chat under the top bar (and its horizontal tabs, in a build that has them).
        let tabsButton = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabsButton.waitForExistence(timeout: 20), "\(p): the page\n\(app.debugDescription)")
        pause(1.5)
        shot(app, "\(p)-1-chat")

        // The grid: its bottom bar in both placements, More in its top row.
        openGrid(app)
        shot(app, "\(p)-2-grid")
        assertGridControls(app, p)
        app.buttons["tabs.overview.more"].tap()
        pause(0.6)
        shot(app, "\(p)-3-grid-more")
        assertCloseAllInMore(app, p)
        // New's menu, where it is.
        let new = app.buttons.matching(NSPredicate(format: "label == 'New' OR label == 'New Tab'")).allElementsBoundByIndex
            .first { $0.isHittable }
        if let new {
            new.tap()
            pause(0.8)
            shot(app, "\(p)-4-grid-new-menu")
            // Closed with a tap on the header's title: at the largest text the menu rises past the grid's middle,
            // and a tap there chose New Terminal, which left the grid (and zsh's card) behind.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
            pause(0.8)
            XCTAssertTrue(app.staticTexts["workspace.grid.title"].exists, "\(p): still on the grid after New's menu\n\(app.debugDescription)")
        } else {
            XCTFail("\(p): New\n\(app.debugDescription)")
        }

        // The terminal, from its card.
        let zsh = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'zsh' AND label ENDSWITH ', tab'")).firstMatch
        if zsh.waitForExistence(timeout: 5) {
            // Inside the card's picture: its accessibility frame runs past the picture and title
            // (a tap at 75 % landed between rows), and its top can sit under the header at AX5.
            // The frame can also be the card's picture at full size ({{209, 410}, {402, 1357}} on a
            // 402 x 874 screen), so a fraction of it lands off screen: then points a little in from its
            // top-left corner, which is where the card is drawn. Only points on the grid are tapped.
            let grid = app.staticTexts["workspace.grid.title"]
            let screen = app.windows.firstMatch.frame, card = zsh.frame
            let fractions = [0.35, 0.2, 0.5].map { CGVector(dx: card.width * 0.5, dy: card.height * $0) }
            let corner = [60.0, 30.0, 100.0].map { CGVector(dx: min(60, card.width * 0.5), dy: $0) }
            let onGrid = (fractions + corner).filter {
                let y = card.minY + $0.dy
                return card.minX + $0.dx < screen.maxX && y > screen.height * 0.12 && y < screen.height * 0.85
            }
            for offset in onGrid where grid.exists {
                zsh.coordinate(withNormalizedOffset: .zero).withOffset(offset).tap()
                _ = grid.waitForNonExistence(timeout: 3)
            }
            XCTAssertFalse(grid.exists, "\(p): zsh's card opened the terminal\n\(app.debugDescription)")
            pause(1.5)
            shot(app, "\(p)-5-terminal")
            if let field = composer(app) {
                field.tap()
                pause(1.5)
                shot(app, "\(p)-6-terminal-keyboard")
                assertBackAboveKeyboard(app, p)
            }
        } else {
            XCTFail("\(p): zsh's card\n\(app.debugDescription)")
        }
        app.terminate()

        // The agent chat with its composer's keyboard up: Back stays one tap away with a top bar.
        app = open(placement: placement, appearance: appearance, largest: largest)
        defer { app.terminate() }
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch.waitForExistence(timeout: 20))
        pause(1.0)
        if let field = composer(app) {
            field.tap()
            pause(1.5)
            shot(app, "\(p)-7-chat-keyboard")
            assertBackAboveKeyboard(app, p)
        } else {
            XCTFail("\(p): the chat's composer\n\(app.debugDescription)")
        }
    }

    @MainActor
    private func dock(placement: String, appearance: String) {
        let p = "dock-\(placement)-\(appearance)"
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-tab-history", "dock", "-cmux-mobile-tab-history-steps", "2",
                                "-cmux-mobile-tab-history-back", "1",
                                "-devswitch.shell.toolbarPlacement", placement,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Back"].firstMatch.waitForExistence(timeout: 20), "\(p) Back\n\(app.debugDescription)")
        // The real pages load and the script walks two links and one step back.
        pause(14)
        let back = app.buttons["Back"].firstMatch, pageBack = app.buttons["Page Back"].firstMatch
        XCTAssertTrue(pageBack.waitForExistence(timeout: 10), "\(p): the dock\n\(app.debugDescription)")
        shot(app, "\(p)-1-page")
        let screen = app.windows.firstMatch.frame
        if pageBack.exists, back.exists {
            print("CMUX_TOOLBAR_PLACEMENT \(p) back=\(back.frame) dock=\(pageBack.frame)")
            if placement == "top" {
                XCTAssertLessThan(pageBack.frame.minY, screen.height * 0.25, "\(p): the dock is under the top bar")
                XCTAssertGreaterThan(pageBack.frame.minY, back.frame.maxY, "\(p): one row under Back")
                XCTAssertEqual(pageBack.frame.minX, back.frame.minX, accuracy: 2, "\(p): lined up with Back")
            } else {
                XCTAssertGreaterThan(pageBack.frame.minY, screen.height * 0.75, "\(p): the dock is on the bottom edge")
            }
        }
        pageBack.tap()
        pause(3)
        shot(app, "\(p)-2-page-back")
    }

    // MARK: Helpers

    @MainActor
    private func open(placement: String?, appearance: String, largest: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        if let placement { app.launchArguments += ["-devswitch.shell.toolbarPlacement", placement] }
        if largest {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        app.passFirstRunSetup()
        // `ws-strip` (a build with horizontal tabs' mock data), else the mock `cmux` workspace.
        let strip = app.buttons["workspace.row.ws-strip"], cmux = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(cmux.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        let id = strip.exists ? "ws-strip" : "ws-cmux"
        (strip.exists ? strip : cmux).tap()
        _ = app.descendants(matching: .any)["workspace.\(id)"].waitForExistence(timeout: 15)
        return app
    }

    @MainActor
    private func openGrid(_ app: XCUIApplication) {
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "Tabs\n\(app.debugDescription)")
        tabs.tap()
        _ = app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10)
        pause(1.5)
    }

    /// The grid's bottom bar ((+) bottom-left, "N Tabs", Done bottom-right) and More in its top row,
    /// in either placement.
    @MainActor
    private func assertGridControls(_ app: XCUIApplication, _ label: String) {
        let screen = app.windows.firstMatch.frame
        let low = screen.height * 0.75
        let dones = app.buttons.matching(NSPredicate(format: "label == 'Done'")).allElementsBoundByIndex.filter { $0.frame.width > 0 }
        let news = app.buttons.matching(NSPredicate(format: "label == 'New' OR label == 'New Tab'")).allElementsBoundByIndex
            .filter { $0.frame.width > 0 }
        print("CMUX_TOOLBAR_PLACEMENT \(label) done=\(dones.map(\.frame)) new=\(news.map(\.frame))")
        // Done's accessibility frame can span the bar's glass, (+) to Done, while its checkmark is drawn
        // at the right end (GridBottomBarUITests reads it the same way): its trailing edge is the check.
        XCTAssertNotNil(dones.first { $0.frame.minY > low && $0.frame.maxX > screen.width * 0.7 }, "\(label): Done at the bottom-right\n\(app.debugDescription)")
        XCTAssertNotNil(news.first { $0.frame.minY > low && $0.frame.maxX < screen.width * 0.3 }, "\(label): (+) at the bottom-left\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["tabs.overview.more"].exists, "\(label): More in the top row")
        let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ Tabs?'")).allElementsBoundByIndex
            .filter { $0.frame.minY > low }
        XCTAssertFalse(count.isEmpty, "\(label): the bottom bar's count")
        // Back stays on the row with More at every text size (the header once grew past it at AX5).
        let back = app.buttons["Workspaces"].firstMatch, more = app.buttons["tabs.overview.more"]
        if back.exists, more.exists {
            XCTAssertEqual(back.frame.midY, more.frame.midY, accuracy: 1, "\(label): Back and More share the row")
        }
    }

    /// The page's Back is on screen and above the keyboard.
    @MainActor
    private func assertBackAboveKeyboard(_ app: XCUIApplication, _ label: String) {
        let keyboard = app.keyboards.firstMatch
        let back = app.buttons["Back"].firstMatch
        guard keyboard.waitForExistence(timeout: 3), back.exists else { return }
        print("CMUX_TOOLBAR_PLACEMENT \(label) keyboard=\(keyboard.frame) back=\(back.frame)")
        XCTAssertLessThan(back.frame.maxY, keyboard.frame.minY, "\(label): Back above the keyboard")
        XCTAssertTrue(back.isHittable, "\(label): Back is hittable with the keyboard up")
    }

    @MainActor
    private func composer(_ app: XCUIApplication) -> XCUIElement? {
        // The chat's collapsed Reply bar opens its field and keyboard; the terminal raises its keyboard from the key row.
        let ids = ["agentChat.composer.collapsed", "chat.composer.field", "conversation.composer.text",
                   "terminal.key.keyboard", "terminal.keyboardToggle"]
        // Only one whose middle is on screen is asked for hittability: the paged strip keeps the other tabs'
        // pages (a chat's collapsed Reply bar beside the terminal) off to the side, and on iOS 26.5 asking
        // one of those fails the test ("Activation point invalid").
        let screen = app.windows.firstMatch.frame
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ids))
            .allElementsBoundByIndex.first {
                $0.exists && !$0.frame.isEmpty && screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) && $0.isHittable
            }
        if field == nil { print("CMUX_TOOLBAR_PLACEMENT no composer field") }
        return field
    }

    /// More's menu hangs from More and holds the workspace's rows, Close All Tabs last; at the largest
    /// text it scrolls, so a swipe inside it brings that row up. It closes with a tap below it: the
    /// grid's middle sits under the menu now, so a tap there would choose a row.
    @MainActor
    private func assertCloseAllInMore(_ app: XCUIApplication, _ p: String) {
        let closeAll = app.buttons["Close All Tabs"].firstMatch
        XCTAssertTrue(app.buttons["Select Tabs"].firstMatch.waitForExistence(timeout: 5), "\(p): More's menu\n\(app.debugDescription)")
        for _ in 0..<6 where !(closeAll.exists && closeAll.isHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.55))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.2)))
            pause(0.5)
        }
        XCTAssertTrue(closeAll.exists && closeAll.isHittable, "\(p): Close All Tabs in More's menu\n\(app.debugDescription)")
        shot(app, "\(p)-3b-grid-more-end")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.84)).tap()
        _ = app.buttons["Select Tabs"].firstMatch.waitForNonExistence(timeout: 3)
        XCTAssertFalse(app.buttons["Select Tabs"].firstMatch.exists, "\(p): More's menu closed\n\(app.debugDescription)")
        pause(0.5)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        // Wall clock of the shot, to find it in the step's screen recording.
        print("CMUX_TOOLBAR_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "toolbar-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
