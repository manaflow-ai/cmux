import XCTest

/// Every scrolling screen has the system's top scroll edge effect under its top bar (Aziz, 2026-12-04:
/// "ensure that all tabs that have a scroll have a scroll edge effect at the top toolbar. I'm noticing
/// that it's not present in places like the GUI agent tab").
///
/// Each screen is scrolled mid-content with real drags, light and dark, and three frames are taken
/// 40 pt apart. What the edge does shows in how much the content changes between them, row by row:
/// at the top of the screen, under the clock and the bar, the effect fades the content into the
/// ground, so the rows there change far less than the rows in the middle of the screen. Without it
/// the content passes under the clock as sharp as anywhere else. The DEBUG edge probe
/// (`-cmux-edge-probe`, `ScrollEdgeProbe`) adds what UIKit built: each scroll view's top edge effect
/// and the edge effect views on screen.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TopScrollEdgeAuditUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class TopScrollEdgeAuditUITests: XCTestCase {
    override func setUp() {
        // Every screen is its own record: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testA_WorkspaceTabsLight() { workspaceTabs("light") }
    @MainActor func testB_WorkspaceTabsDark() { workspaceTabs("dark") }
    @MainActor func testC_ScreensLight() { screens("light") }
    @MainActor func testD_ScreensDark() { screens("dark") }

    // MARK: A workspace's tabs: the agent chat, the terminal, a web page, Customize Keys

    @MainActor
    private func workspaceTabs(_ a: String) {
        let app = launch(a, ["-cmux-mobile-tab", "workspaces"], env: ["CMUX_MOBILE_MOCK_STRIP": "1"])
        defer { app.terminate() }
        app.passFirstRunSetup()
        let strip = app.buttons["workspace.row.ws-strip"], cmux = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(cmux.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        (strip.exists ? strip : cmux).tap()
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 20), "\(a): the workspace\n\(app.debugDescription)")
        pause(2.5)

        // The agent chat opens at its latest message: up the transcript.
        record(app, a, "chat", towardTop: true)
        if openTab(app, "zsh") {
            pause(2.5)
            record(app, a, "terminal", towardTop: true)
        }
        if openTab(app, "Swift") {
            pause(8)
            record(app, a, "browser", towardTop: false)
        }
        // A sheet with a list: Customize Keys, from the terminal's key row.
        if openTab(app, "zsh") {
            pause(2)
            let customize = app.buttons["terminal.key.customize"]
            if customize.waitForExistence(timeout: 5), !customize.frame.isEmpty {
                customize.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                pause(2)
                record(app, a, "customize-keys", towardTop: false)
            } else {
                XCTFail("\(a): Customize Keys\n\(app.debugDescription)")
            }
        }
    }

    // MARK: The other screens

    @MainActor
    private func screens(_ a: String) {
        let list = ["CMUX_MOBILE_LIST_COUNT": "30", "CMUX_MOBILE_LIST_PASSES": "0"]
        let screens: [(name: String, arguments: [String], env: [String: String], towardTop: Bool, settle: TimeInterval)] = [
            ("chief", ["-cmux-mobile-demo", "chief-open"], [:], true, 6),
            ("file-preview", ["-cmux-mobile-demo", "file-preview"], [:], false, 6),
            ("home", ["-cmux-mobile-tab", "home"], list.merging(["CMUX_MOBILE_LIST_SCREEN": "home"]) { $1 }, false, 4),
            ("workspaces", ["-cmux-mobile-tab", "workspaces"], list.merging(["CMUX_MOBILE_LIST_SCREEN": "workspaces"]) { $1 }, false, 4),
            ("settings", ["-cmux-mobile-tab", "settings"], [:], false, 4),
            ("new-message", ["-cmux-mobile-demo", "new-message-many"], [:], false, 6),
            ("diff", [], list.merging(["CMUX_MOBILE_LIST_SCREEN": "diff", "CMUX_MOBILE_LIST_COUNT": "6"]) { $1 }, false, 8),
        ]
        for screen in screens {
            let app = launch(a, screen.arguments, env: screen.env)
            pause(screen.settle)
            record(app, a, screen.name, towardTop: screen.towardTop)
            app.terminate()
        }
    }

    // MARK: One screen's record

    /// Its frame as opened, then three frames mid-content 40 pt apart, each with the edge probe's
    /// report and the bar's bottom. `towardTop`: the screen opens at its end (a chat), so the drags
    /// pull the content down toward its top.
    @MainActor
    private func record(_ app: XCUIApplication, _ a: String, _ screen: String, towardTop: Bool) {
        let name = "\(a)-\(screen)"
        save(app, "\(name)-0-open")
        let sign: CGFloat = towardTop ? 1 : -1
        drag(app, by: sign * app.frame.height * 0.4)
        pause(1.2)
        save(app, "\(name)-1-mid")
        drag(app, by: sign * 40)
        pause(1.2)
        save(app, "\(name)-2-mid")
        drag(app, by: sign * 40)
        pause(1.2)
        save(app, "\(name)-3-mid")
    }

    /// A slow drag through the screen's middle that holds before lifting: the content moves with the
    /// finger and stays there, no fling.
    @MainActor
    private func drag(_ app: XCUIApplication, by dy: CGFloat) {
        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        let start = mid.withOffset(CGVector(dx: 0, dy: -dy / 2))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                    withVelocity: 500, thenHoldForDuration: 0.5)
    }

    @MainActor
    private func save(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        let image = XCTAttachment(data: screenshot.pngRepresentation, uniformTypeIdentifier: "public.png")
        image.name = "audit-\(name).png"
        image.lifetime = .keepAlways
        add(image)
        let probe = app.descendants(matching: .any)["edge.probe"]
        let report = probe.exists ? (probe.value as? String ?? "") : "probe not reachable"
        let tabs = tabsButton(app)
        let bar = app.navigationBars.firstMatch
        let frames = [
            "screen=\(rect(app.frame))",
            "tabs=\(tabs.exists ? rect(tabs.frame) : "none")",
            "navbar=\(bar.exists ? rect(bar.frame) : "none")",
        ].joined(separator: "\n")
        let text = XCTAttachment(string: frames + "\n" + report)
        text.name = "audit-\(name).txt"
        text.lifetime = .keepAlways
        add(text)
        print("CMUX_EDGE_AUDIT \(name) \(frames.replacingOccurrences(of: "\n", with: " "))")
    }

    private func rect(_ r: CGRect) -> String {
        String(format: "%.1f,%.1f,%.1f,%.1f", r.minX, r.minY, r.width, r.height)
    }

    // MARK: Helpers (as TopScrollEdgeUITests)

    @MainActor
    private func launch(_ appearance: String, _ arguments: [String], env: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top", "-cmux-edge-probe"] + arguments
        app.launch()
        return app
    }

    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
    }

    /// Opens the tab whose grid card's title starts with `title`, from the grid.
    @MainActor
    private func openTab(_ app: XCUIApplication, _ title: String) -> Bool {
        let tabs = tabsButton(app)
        guard tabs.waitForExistence(timeout: 10) else {
            XCTFail("Tabs\n\(app.debugDescription)")
            return false
        }
        tabs.tap()
        _ = app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10)
        pause(1.5)
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH ', tab'", title)).firstMatch
        guard card.waitForExistence(timeout: 5) else {
            XCTFail("\(title)'s card\n\(app.debugDescription)")
            return false
        }
        let grid = app.staticTexts["workspace.grid.title"]
        for dy in [0.35, 0.2, 0.5] where grid.exists {
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            _ = grid.waitForNonExistence(timeout: 3)
        }
        pause(1.5)
        XCTAssertFalse(grid.exists, "\(title): the card opened its tab\n\(app.debugDescription)")
        return !grid.exists
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
