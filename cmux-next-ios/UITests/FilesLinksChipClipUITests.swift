import XCTest

/// A terminal's Files and Links sheet: its filter chips sit wholly below the sheet's navigation bar
/// (Aziz, 2026-12-15, iOS 27.3: "the category chip is slightly covered"; the bar's background
/// covered the top of "All 0"). The geometry check does not depend on how a given iOS draws the
/// bar: the first chip's top must be at or below the bar's bottom edge, and the chip hittable.
///
/// - `testFromTabDrawer…`: the mock strip workspace's terminal tab, Files and Links from the tab drawer,
///   at the medium and large detents, light and dark.
/// - `testEmpty`: the terminal demo page with nothing referenced yet (the sheet in Aziz's screenshot:
///   "All 0", Nothing referenced), at the medium and large detents.
/// - `testWithItems…`: the terminal demo page with references of several kinds: the first chip, then
///   another chip selected, then the list scrolled; and the same at the largest accessibility text size,
///   where the chips grow with their text.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=FilesLinksChipClipUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class FilesLinksChipClipUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testFromTabDrawerDark() { fromTabDrawer("dark") }
    @MainActor func testFromTabDrawerLight() { fromTabDrawer("light") }
    @MainActor func testEmpty() { empty() }
    @MainActor func testWithItems() { withItems("default", textSize: nil) }
    @MainActor func testWithItemsLargestText() { withItems("ax-xxxl", textSize: "UICTContentSizeCategoryAccessibilityXXXL") }

    // MARK: Scenarios

    @MainActor
    private func fromTabDrawer(_ appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_ACTIVE_ID"] = "t-strip-zsh"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top"]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else { return XCTFail("workspace row\n\(app.debugDescription)") }
        row.tap()
        let chip = app.buttons["tabs.strip.chip.t-strip-zsh"].firstMatch
        guard waitFor(15, { chip.exists && chip.isSelected }) else {
            return XCTFail("the workspace did not open on its terminal\n\(app.debugDescription)")
        }
        pause(1.5)
        guard openDrawer(app) else { return XCTFail("the tab's menu did not open\n\(app.debugDescription)") }
        filesRow(app).tap()
        mediumAndLarge(app, "drawer-\(appearance)")
    }

    @MainActor
    private func empty() {
        XCUIDevice.shared.appearance = .dark
        let app = demo(["-CmuxMobileTerminalDemoNoIntro"])
        defer { app.terminate() }
        guard openedByDemo(app) else { return }
        XCTAssertTrue(app.staticTexts["Nothing referenced"].waitForExistence(timeout: 5), "the empty state\n\(app.debugDescription)")
        XCTAssertEqual(app.buttons["artifacts.filter.all"].firstMatch.label, "All 0")
        mediumAndLarge(app, "empty")
    }

    /// The chips at the sheet's medium detent, then at its large one (the grabber dragged to the top).
    @MainActor
    private func mediumAndLarge(_ app: XCUIApplication, _ name: String) {
        checkChips(app, "\(name)-medium")
        let mediumTop = navigationBar(app).frame.minY
        navigationBar(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
        pause(1.5)
        let largeTop = navigationBar(app).frame.minY
        XCTAssertLessThan(largeTop, mediumTop - 100, "\(name): the sheet did not reach its large detent (bar top \(mediumTop) to \(largeTop))")
        checkChips(app, "\(name)-large")
    }

    /// The terminal demo page (the workspace tab page, Files and Links presented as in the app), which
    /// opens Files and Links and leaves it open.
    @MainActor
    private func demo(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoEmbedded",
                                "-CmuxMobileTerminalDemoPhases", "filesopen"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func openedByDemo(_ app: XCUIApplication) -> Bool {
        let note = app.staticTexts["debug.terminal-demo"].firstMatch
        guard waitFor(40, { note.exists && note.label == "files open" }) else {
            XCTFail("the demo did not open Files and Links\n\(app.debugDescription)")
            return false
        }
        return true
    }

    @MainActor
    private func withItems(_ name: String, textSize: String?) {
        XCUIDevice.shared.appearance = .dark
        let app = demo(textSize.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? [])
        defer { app.terminate() }
        guard openedByDemo(app) else { return }
        checkChips(app, "items-\(name)-all")
        // The chips grow with the text: at the largest size a chip's text no longer fits a 34 pt
        // capsule, and a fixed one let it spill over the bar and the list.
        if textSize != nil {
            let height = app.buttons["artifacts.filter.all"].firstMatch.frame.height
            XCTAssertGreaterThan(height, 44, "\(name): the All chip stayed \(height) pt tall at the largest text size")
        }
        // Another chip selected: the row keeps its place.
        let query = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'artifacts.filter.'"))
        XCTAssertTrue(waitFor(20, { query.count > 2 }), "\(name): the demo's references make several chips")
        let chips = query.allElementsBoundByIndex
        print("CMUX_FILES_CHIPS \(name): \(chips.map(\.identifier).joined(separator: " "))")
        if let other = chips.first(where: { $0.identifier != "artifacts.filter.all" && $0.isHittable }) {
            other.tap()
            pause(1)
            checkChips(app, "items-\(name)-\(other.identifier.replacingOccurrences(of: "artifacts.filter.", with: ""))")
            app.buttons["artifacts.filter.all"].firstMatch.tap()
            pause(1)
        } else {
            XCTFail("\(name): no other chip to select: \(chips.map(\.identifier))")
        }
        // The list scrolled (the first swipe can take the sheet to its large detent; the next scrolls).
        let list = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        for _ in 0..<2 {
            list.swipeUp(velocity: .slow)
            pause(1)
        }
        checkChips(app, "items-\(name)-scrolled")
    }

    // MARK: Geometry

    @MainActor
    private func navigationBar(_ app: XCUIApplication) -> XCUIElement {
        let named = app.navigationBars["Files and Links"].firstMatch
        return named.exists ? named : app.navigationBars.containing(.staticText, identifier: "Files and Links").firstMatch
    }

    /// The first chip lies wholly below the sheet's navigation bar and takes a tap; a screenshot of the state.
    @MainActor
    private func checkChips(_ app: XCUIApplication, _ name: String) {
        let first = app.buttons["artifacts.filter.all"].firstMatch
        guard first.waitForExistence(timeout: 10) else { return XCTFail("\(name): no All chip\n\(app.debugDescription)") }
        let bar = navigationBar(app)
        guard bar.waitForExistence(timeout: 5) else { return XCTFail("\(name): no Files and Links bar\n\(app.debugDescription)") }
        pause(0.8)
        shot(name)
        let chip = first.frame, header = bar.frame
        print("CMUX_FILES_CHIP \(name): bar=\(header) chip=\(chip) gap=\(chip.minY - header.maxY)")
        XCTAssertGreaterThanOrEqual(chip.minY, header.maxY - 0.5,
                                    "\(name): the All chip's top (\(chip.minY)) is under the bar, whose bottom is \(header.maxY)")
        XCTAssertTrue(first.isHittable, "\(name): the All chip does not take a tap")
    }

    // MARK: Helpers

    @MainActor
    private func openDrawer(_ app: XCUIApplication) -> Bool {
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        guard strip.waitForExistence(timeout: 5) else { return false }
        let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.first { $0.isSelected }
        let x = active?.frame.midX ?? app.frame.midX
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: strip.frame.midY)).tap()
            // The chip's tap opens the tab's menu: a native menu here, with a Files and Links row.
            if filesRow(app).waitForExistence(timeout: 3) {
                pause(0.5)
                return true
            }
            pause(1.6)
        }
        return false
    }

    /// The tab menu's Files and Links row (by identifier, else by title).
    @MainActor
    private func filesRow(_ app: XCUIApplication) -> XCUIElement {
        let byID = app.buttons["tabs.tabMenu.Files and Links"].firstMatch
        return byID.exists ? byID : app.buttons["Files and Links"].firstMatch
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
    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "files-chips-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
