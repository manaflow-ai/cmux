import XCTest

/// The page menu's prototypes (developer switch `devswitch.tabs.pageMenu`; Aziz, 2026-12-06: "since
/// we have a top drawer menu this native menu has most of its actions duplicated"). For each variant,
/// on the mock strip workspace's agent chat, terminal and web page, in light and dark: the menu a
/// web page's ≡ opens (its bottom row), the same variant's menu on an agent chat and a terminal
/// (which have no ≡ in this layout; the DEBUG hook `-tabs-kit-demo-page-menu` opens it from the top
/// bar), B's More submenu and C's All Actions… (the command palette). Each state is a screenshot; a
/// `PAGEMENU_MARK` line gives each menu's opening time for the recording, and `PAGEMENU_ROWS` its
/// rows (the attachment `pagemenu-log-<appearance>-<variant>.txt`, since the run keeps attachments):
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
    /// This walk's PAGEMENU_MARK and PAGEMENU_ROWS lines.
    private var log: [String] = []

    @MainActor func testVariantsLight() { for variant in Self.variants { walk(variant, "light") } }
    @MainActor func testVariantsDark() { for variant in Self.variants { walk(variant, "dark") } }

    @MainActor
    private func walk(_ variant: String, _ appearance: String) {
        let name = "\(appearance)-\(variant)"
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top",
                                "-devswitch.tabs.pageMenu", variant,
                                // Opens the active tab's page menu as each tab settles (TabsView).
                                "-tabs-kit-demo-page-menu"]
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
        XCTAssertTrue(row.waitForExistence(timeout: 30), "\(name): workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "\(name): strip\n\(app.debugDescription)")

        // The agent chat: the first tab; the hook opens its menu.
        mark(name, "agent")
        if waitForMenu(app, variant, 8) {
            capture(app, variant, "\(name)-agent")
        } else {
            XCTFail("\(name) agent: no menu\n\(app.debugDescription)")
        }
        close(app)

        // The terminal: paged to it; the hook opens its menu.
        if select(app, "t-strip-zsh", name) {
            mark(name, "terminal")
            if waitForMenu(app, variant, 8) {
                capture(app, variant, "\(name)-terminal")
            } else {
                XCTFail("\(name) terminal: no menu\n\(app.debugDescription)")
            }
            close(app)
        } else {
            XCTFail("\(name): could not page to the terminal\n\(app.debugDescription)")
        }

        // The web page: the hook's menu goes away, then its own ≡ in the bottom row.
        if select(app, "t-strip-docs", name) {
            _ = waitForMenu(app, variant, 6)
            close(app)
            let menuButton = app.buttons["browser.pageMenu"].firstMatch
            XCTAssertTrue(menuButton.waitForExistence(timeout: 8), "\(name): the web page's ≡\n\(app.debugDescription)")
            pause(0.6)
            shot(app, "\(name)-browser-0-page")
            mark(name, "browser")
            menuButton.tap()
            if waitForMenu(app, variant, 6) {
                capture(app, variant, "\(name)-browser")
            } else {
                XCTFail("\(name) browser: the ≡ opened no menu\n\(app.debugDescription)")
            }
            close(app)
        } else {
            XCTFail("\(name): could not page to the web page\n\(app.debugDescription)")
        }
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
            let closeButton = app.buttons["palette.close"].firstMatch
            if closeButton.exists { closeButton.tap() }
            XCTAssertTrue(palette.waitForNonExistence(timeout: 5), "\(name): the palette closed")
            pause(0.6)
        default:
            break
        }
    }

    /// The variant's menu is up: the page menu's list, or (D) the drawer.
    @MainActor
    private func waitForMenu(_ app: XCUIApplication, _ variant: String, _ seconds: TimeInterval) -> Bool {
        waitFor(seconds) { self.menuIsOpen(app) }
    }

    @MainActor
    private func menuIsOpen(_ app: XCUIApplication) -> Bool {
        app.descendants(matching: .any)["tabs.pageMenu.list"].firstMatch.exists || app.buttons["tabs.tabDrawer.close"].firstMatch.exists
    }

    /// Closes whatever menu is up: the drawer's close button, or a tap outside the page menu.
    @MainActor
    private func close(_ app: XCUIApplication) {
        let drawerClose = app.buttons["tabs.tabDrawer.close"].firstMatch
        if drawerClose.exists {
            drawerClose.tap()
        } else if app.descendants(matching: .any)["tabs.pageMenu.list"].firstMatch.exists {
            // Right of the 250-point panel, halfway down: the menu's dimmed outside.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.45)).tap()
        }
        XCTAssertTrue(waitFor(3) { !self.menuIsOpen(app) }, "the menu closed\n\(app.debugDescription)")
        pause(0.5)
    }

    /// Makes `id` the active tab the way a person does: a tap on the chip next to the current one,
    /// toward `id` (ChipTabMenuUITests). A menu the hook opened on a tab passed on the way is closed
    /// first.
    @MainActor
    private func select(_ app: XCUIApplication, _ id: String, _ name: String) -> Bool {
        let chip = app.buttons["tabs.strip.chip.\(id)"].firstMatch
        let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long"]
        for _ in 0..<8 {
            if menuIsOpen(app) { close(app) }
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
            pause(0.7)
            note("PAGEMENU_MARK \(name) page tap toward \(id): strip=\(strip.value as? String ?? "-")")
        }
        return chip.exists && chip.isSelected
    }

    /// The open menu's rows, for the log.
    @MainActor
    private func menuRows(_ app: XCUIApplication, _ variant: String) -> String {
        let prefix = app.buttons["tabs.tabDrawer.close"].exists ? "tabs.tabMenu." : "tabs.pageMenu."
        return app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).allElementsBoundByIndex
            .filter { $0.identifier != "tabs.tabDrawer.close" }.map(\.label).joined(separator: " | ")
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
