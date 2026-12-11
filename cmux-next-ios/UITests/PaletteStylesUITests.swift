import XCTest

/// The command palette in every style of Developer > Command Palette Style, light and dark: opened
/// the way that style offers (the composer's ⌘ button under Thumb, Cmd-Shift-P otherwise, and the
/// tab menu's Command Palette… once), then empty, typed, with no match, and Return running the first
/// row. Each state a screenshot:
///
///     scripts/ci/ios-sim-run --ref SHA --arg test --arg ui=PaletteStylesUITests --arg video \
///       --artifact artifacts/ios-sim/evidence.zip
final class PaletteStylesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testStylesDark() { walk("dark") }
    @MainActor func testStylesLight() { walk("light") }

    /// Grid first: its tiles are the ones under review.
    static let styles = ["grid", "sheet", "spotlight", "thumb", "detent"]

    @MainActor
    private func walk(_ appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        for style in Self.styles {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
            app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.settings.appearance", appearance,
                                    "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                    "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                    "-devswitch.shell.toolbarPlacement", "top",
                                    "-devswitch.palette.style", style]
            app.launchArguments += ZeroArm.arguments
            app.launch()
            app.passFirstRunSetup()
            let row = app.buttons["workspace.row.ws-strip"]
            XCTAssertTrue(row.waitForExistence(timeout: 30), "\(style): workspace row\n\(app.debugDescription)")
            row.tap()
            XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].firstMatch.waitForExistence(timeout: 15), "\(style): strip")
            pause(1.5)
            let a = "\(appearance)-\(style)"
            shot(app, "\(a)-0-page")

            open(app, style)
            let palette = app.descendants(matching: .any)["palette"].firstMatch
            XCTAssertTrue(palette.waitForExistence(timeout: 5), "\(a): the palette opened\n\(app.debugDescription)")
            pause(0.9)
            shot(app, "\(a)-1-open")
            scrolled(app, style, "\(a)-1b-open-scrolled")

            let field = fieldOf(app)
            field.tap()
            pause(0.6)
            field.typeText("new")
            pause(0.8)
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'palette.row.'")).firstMatch.exists,
                          "\(a): typing shows rows")
            shot(app, "\(a)-2-typed")
            scrolled(app, style, "\(a)-2b-typed-scrolled")
            field.tap()
            pause(0.4)

            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3) + "zzqx")
            pause(0.6)
            shot(app, "\(a)-3-no-results")

            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "search tabs\n")
            // Return ran the first row (Search Tabs…): the palette closed, then opened again on tabs.
            pause(1.4)
            shot(app, "\(a)-4-ran-search-tabs")
            XCTAssertTrue(palette.waitForExistence(timeout: 5), "\(a): Search Tabs… reopened the palette on tabs")
            app.terminate()
        }
    }

    /// Opens the palette the way `style` offers it.
    @MainActor
    private func open(_ app: XCUIApplication, _ style: String) {
        switch style {
        case "thumb":
            let button = app.buttons["agentChat.composer.palette"].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 8), "thumb: the composer's ⌘ button\n\(app.debugDescription)")
            button.tap()
        case "sheet":
            // The tab menu's row: tap the active chip, then Command Palette….
            let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
            // The menu's row ("Command Palette…"), not the app's hidden zero-size key button
            // ("Command Palette", PaletteKeys).
            let item = app.buttons.matching(NSPredicate(format: "label == %@", "Command Palette…")).firstMatch
            if item.waitForExistence(timeout: 4), item.isHittable { item.tap() } else { app.typeKey("p", modifierFlags: [.command, .shift]) }
        default:
            app.typeKey("p", modifierFlags: [.command, .shift])
        }
    }

    /// The palette's list scrolled away from its resting edge, so rows sit under the other edge
    /// (the screenshot shows the system's scroll edge effect there), then scrolled back.
    @MainActor
    private func scrolled(_ app: XCUIApplication, _ style: String, _ name: String) {
        let list = style == "sheet" ? app.collectionViews.firstMatch
            : app.scrollViews.matching(identifier: "palette.results").firstMatch
        guard list.waitForExistence(timeout: 2) else {
            XCTFail("\(name): no palette list\n\(app.debugDescription)")
            return
        }
        // A swipe, never a press: a slow press-and-drag that started on a row was read as a tap
        // and ran it (Spotlight ran New Agent Chat). Thumb's list rests at its bottom (the best
        // match by the field), so it is pulled down instead.
        if style == "thumb" { list.swipeDown(velocity: .slow) } else { list.swipeUp(velocity: .slow) }
        pause(0.6)
        shot(app, name)
        XCTAssertTrue(app.descendants(matching: .any)["palette"].firstMatch.exists, "\(name): the swipe left the palette open")
    }

    @MainActor
    private func fieldOf(_ app: XCUIApplication) -> XCUIElement {
        let own = app.textFields["palette.field"].firstMatch
        if own.waitForExistence(timeout: 2) { return own }
        let search = app.searchFields.firstMatch
        return search.exists ? search : app.textFields.firstMatch
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "palette-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
