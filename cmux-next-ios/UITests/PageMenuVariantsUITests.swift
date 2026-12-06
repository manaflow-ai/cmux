import XCTest

/// The page menu's prototypes (developer switch `devswitch.tabs.pageMenu`; Aziz, 2026-12-06: "since
/// we have a top drawer menu this native menu has most of its actions duplicated"). For each variant,
/// on the mock strip workspace's agent chat, terminal and web page, in light and dark: the menu a
/// web page's ≡ opens (its bottom row), the same variant's menu on an agent chat and a terminal
/// (which have no ≡ in this layout; the DEBUG hook `-tabs-kit-demo-page-menu` opens it from the top
/// bar), B's More submenu and C's All Actions… (the command palette). Each variant and kind is its
/// own launch, opened on that tab (`CMUX_MOBILE_MOCK_STRIP_ACTIVE_ID`). Each state is a screenshot; a
/// `PAGEMENU_MARK` line gives each menu's opening time for the recording, and `PAGEMENU_ROWS` its
/// rows (the attachment `pagemenu-log-<appearance>-<variant>-<kind>.txt`: the run keeps attachments):
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=PageMenuVariantsUITests --arg video --arg device=iPhone,17,Pro,Max \
///       --artifact artifacts/ios-sim/evidence.zip
final class PageMenuVariantsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    static let variants = ["full", "page", "submenu", "palette", "drawer"]
    static let kinds = [("agent", "t-strip-wellbeing"), ("terminal", "t-strip-zsh"), ("browser", "t-strip-docs")]
    /// This launch's PAGEMENU_MARK and PAGEMENU_ROWS lines.
    private var log: [String] = []

    @MainActor func testVariantsLight() { run("light") }
    @MainActor func testVariantsDark() { run("dark") }

    @MainActor
    private func run(_ appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        for variant in Self.variants {
            for (kind, id) in Self.kinds { shoot(variant, kind, id, appearance) }
        }
    }

    /// One launch on the tab `id`: its menu (an agent chat's and a terminal's from the DEBUG hook, a
    /// web page's from its ≡), captured, then closed.
    @MainActor
    private func shoot(_ variant: String, _ kind: String, _ id: String, _ appearance: String) {
        let name = "\(appearance)-\(variant)-\(kind)"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_ACTIVE_ID"] = id
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top",
                                "-devswitch.tabs.pageMenu", variant]
        // A terminal and an agent chat have no ≡ here: the hook opens their page menu as the tab
        // settles (TabsView).
        if kind != "browser" { app.launchArguments.append("-tabs-kit-demo-page-menu") }
        app.launch()
        log = []
        defer {
            let a = XCTAttachment(string: log.joined(separator: "\n"))
            a.name = "pagemenu-log-\(name).txt"
            a.lifetime = .keepAlways
            add(a)
            app.terminate()
        }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else { return XCTFail("\(name): workspace row\n\(app.debugDescription)") }
        mark(name, "open")
        row.tap()
        let chip = app.buttons["tabs.strip.chip.\(id)"].firstMatch
        guard waitFor(15, { chip.exists && chip.isSelected }) else {
            return XCTFail("\(name): the workspace did not open on \(id)\n\(app.debugDescription)")
        }
        if kind == "browser" {
            let menuButton = app.buttons["browser.pageMenu"].firstMatch
            guard menuButton.waitForExistence(timeout: 10) else { return XCTFail("\(name): the web page's ≡\n\(app.debugDescription)") }
            pause(2)
            shot(app, "\(name)-0-page")
            mark(name, "menu")
            menuButton.tap()
        } else {
            mark(name, "menu")
        }
        guard waitForMenu(app, variant, 8) else { return XCTFail("\(name): no menu\n\(app.debugDescription)") }
        capture(app, variant, name)
        if variant != "palette" { close(app) }
    }

    /// The open menu's screenshot, then B's More and C's All Actions….
    @MainActor
    private func capture(_ app: XCUIApplication, _ variant: String, _ name: String) {
        pause(0.8)
        note("PAGEMENU_ROWS \(name): \(menuRows(app, variant))")
        shot(app, "\(name)-1-menu")
        switch variant {
        case "submenu":
            let more = app.buttons["tabs.pageMenu.pageMenu.more"].firstMatch
            guard more.waitForExistence(timeout: 3) else { return XCTFail("\(name): no More row\n\(app.debugDescription)") }
            more.tap()
            let list = app.descendants(matching: .any)["tabs.pageMenu.list"].firstMatch
            XCTAssertTrue(waitFor(3) { (list.value as? String) == "More" }, "\(name): More opened its rows")
            pause(0.8)
            note("PAGEMENU_ROWS \(name) more: \(menuRows(app, variant))")
            shot(app, "\(name)-2-more")
            let back = app.buttons["tabs.pageMenu.tabs.pageMenu.back"].firstMatch
            if back.exists {
                back.tap()
                XCTAssertTrue(waitFor(3) { (list.value as? String) != "More" }, "\(name): back to the menu's own rows")
            }
        case "palette":
            let all = app.buttons["tabs.pageMenu.pageMenu.allActions"].firstMatch
            guard all.waitForExistence(timeout: 3) else { return XCTFail("\(name): no All Actions… row\n\(app.debugDescription)") }
            all.tap()
            let palette = app.descendants(matching: .any)["palette"].firstMatch
            XCTAssertTrue(palette.waitForExistence(timeout: 6), "\(name): All Actions… opened the palette\n\(app.debugDescription)")
            pause(1.2)
            shot(app, "\(name)-2-palette")
            // The launch ends here; the palette closes with the app.
        default:
            break
        }
    }

    /// The variant's menu is up: the page menu's list, or (D) the chip's native menu.
    @MainActor
    private func waitForMenu(_ app: XCUIApplication, _ variant: String, _ seconds: TimeInterval) -> Bool {
        waitFor(seconds) { self.menuIsOpen(app) }
    }

    @MainActor
    private func menuIsOpen(_ app: XCUIApplication) -> Bool {
        app.descendants(matching: .any)["tabs.pageMenu.list"].firstMatch.exists || chipMenuIsOpen(app)
    }

    /// The chip's native menu is up: its Command Palette… row (every kind's menu has it), a menu
    /// cell, not the page menu's row (ChipTabMenuUITests).
    @MainActor
    private func chipMenuIsOpen(_ app: XCUIApplication) -> Bool {
        !app.descendants(matching: .any)["tabs.pageMenu.list"].firstMatch.exists
            && app.cells.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Command Palette'")).firstMatch.exists
    }

    /// Closes whatever menu is up: a tap outside the chip's menu, or outside the page menu.
    @MainActor
    private func close(_ app: XCUIApplication) {
        if chipMenuIsOpen(app) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        } else if app.descendants(matching: .any)["tabs.pageMenu.list"].firstMatch.exists {
            // Right of the 250-point panel, halfway down: the menu's dimmed outside.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.45)).tap()
        }
        XCTAssertTrue(waitFor(3) { !self.menuIsOpen(app) }, "the menu closed\n\(app.debugDescription)")
        pause(0.5)
    }

    /// The open menu's rows, for the log.
    @MainActor
    private func menuRows(_ app: XCUIApplication, _ variant: String) -> String {
        if chipMenuIsOpen(app) { return app.cells.buttons.allElementsBoundByIndex.map(\.label).joined(separator: " | ") }
        return app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tabs.pageMenu.")).allElementsBoundByIndex
            .map(\.label).joined(separator: " | ")
    }

    /// A line the report cuts the recording by: the wall clock when a menu is about to open.
    @MainActor
    private func mark(_ name: String, _ kind: String) {
        note("PAGEMENU_MARK \(name) \(kind) at \(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    @MainActor
    private func note(_ line: String) {
        print(line)
        log.append(line)
    }

    @MainActor
    private func waitFor(_ seconds: TimeInterval, _ condition: @MainActor () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            pause(0.2)
        }
        return condition()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "pagemenu-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
