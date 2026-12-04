import XCTest

/// New Tab › New Terminal, frame by frame (Aziz, 2026-12-03: "the transition after doing New Tab >
/// New Terminal must be improved ... There's lagginess and the transition feels hard to follow"),
/// and the New Tab menu's titles at every text size ("'new agent chat with' has 'with' clipped").
///
/// The app's frame probe (`-cmux-frame-probe`) samples every display frame from the pick for 3 s:
/// where the new tab's page, its terminal (the connecting cover and the surface), its key row, the
/// strip's chips and the keyboard were drawn (presentation layers), and each frame's length. Its
/// report (`tabs.frame.probe`) lists every frame where the new page or its terminal jumped more than
/// 0.5 pt, was swapped for another view, popped in, moved twice or showed no content, and the hitches.
///
/// The mock Mac makes the tab 1 s after the pick (`-cmux-mobile-mock-create-delay`) and its
/// terminals attach as a live Mac's do (`-cmux-mobile-mock-live-terminals`): the local tab's
/// connecting page, then the Mac's tab taking it over and its session attaching in place.
final class NewTabTransitionUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testNewTerminalTransitionDark() throws { try newTerminal(appearance: "dark") }

    @MainActor
    func testNewTerminalTransitionLight() throws { try newTerminal(appearance: "light") }

    @MainActor
    func testMenuTitlesFitDefaultDark() throws { try menuTitles(appearance: "dark", size: nil) }

    @MainActor
    func testMenuTitlesFitDefaultLight() throws { try menuTitles(appearance: "light", size: nil) }

    @MainActor
    func testMenuTitlesFitLargestDark() throws { try menuTitles(appearance: "dark", size: Self.largest) }

    @MainActor
    func testMenuTitlesFitLargestLight() throws { try menuTitles(appearance: "light", size: Self.largest) }

    @MainActor
    func testMenuTitlesFitExtraLargeLight() throws { try menuTitles(appearance: "light", size: "UICTContentSizeCategoryXXXL") }

    static let largest = "UICTContentSizeCategoryAccessibilityXXXL"

    /// The kinds of problem a frame may not have on the new tab's page, its terminal or its key row.
    static let forbidden: Set<String> = ["jump", "swap", "pop", "empty", "reverse", "twice"]

    @MainActor
    private func newTerminal(appearance a: String) throws {
        let app = open(appearance: a, extra: ["-cmux-mobile-mock-create-delay", "1", "-cmux-mobile-mock-live-terminals",
                                              "-cmux-frame-probe", "-devswitch.tabs.newTabNow", "on",
                                              "-devswitch.tabs.newTabMenu", "on",
                                              // The slide runs with live neighbour pages (they ship off, #74513).
                                              "-devswitch.tabs.liveNeighbors", "on"])
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(rollToMenu(app, center: center, menu: menu), "the New Tab menu opens")
        let row = app.buttons["tabs.newTabMenu.terminal"]
        XCTAssertTrue(row.waitForExistence(timeout: 3), "New Terminal row\n\(app.debugDescription)")
        shot(app, "\(a)-0-menu")
        pause(1.0)
        // The video's clock: this line's epoch is the tap (cut and measured by the report script).
        record("NEWTAB_TRANSITION appearance=\(a) event=tap t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.midX, dy: row.frame.midY)).tap()
        // Nothing queried while the probe samples (XCUI queries stall the app's main thread).
        pause(3.6)
        let typing = app.keyboards.count > 0
        shot(app, "\(a)-1-settled")
        // Live, typed into and focused.
        if typing { app.typeText("echo cmux\n") }
        pause(1.0)
        record("NEWTAB_TRANSITION appearance=\(a) event=typed t=\(String(format: "%.3f", Date().timeIntervalSince1970)) keyboard=\(typing)")
        shot(app, "\(a)-2-typed")

        let reportLabel = app.descendants(matching: .any)["tabs.frame.probe"]
        XCTAssertTrue(reportLabel.waitForExistence(timeout: 5), "the frame probe's report")
        let reportText = reportLabel.label
        let traceText = app.descendants(matching: .any)["tabs.frame.trace"].label
        attach(reportText, "newtab-\(a)-report.json")
        attach(traceText, "newtab-\(a)-trace.json")
        guard let report = try? JSONSerialization.jsonObject(with: Data(reportText.utf8)) as? [String: Any] else {
            return XCTFail("no frame report: \(reportText)")
        }
        let events = report["events"] as? [String: Double] ?? [:]
        // The new tab: the page whose id came active first (`active:<local id>`).
        let opened = events.filter { $0.key.hasPrefix("active:") }.min { $0.value < $1.value }?.key.dropFirst("active:".count)
        let problems = (report["problems"] as? [[String: Any]] ?? [])
        let mine = problems.filter { p in
            guard let marker = p["marker"] as? String, let opened else { return false }
            return marker.contains("page.\(opened)") || marker == "accessory.\(opened)"
        }
        let bad = mine.filter { Self.forbidden.contains($0["kind"] as? String ?? "") }
        let hitches = report["hitches"] as? Int ?? -1
        let hitchMs = report["hitchMs"] as? Double ?? -1
        let ratio = report["hitchRatio"] as? Double ?? -1
        let busy = report["mainBusyMs"] as? Double ?? -1
        let frames = report["frames"] as? Int ?? 0
        let frameMs = report["frameMs"] as? Double ?? 0
        record("NEWTAB_TRANSITION appearance=\(a) opened=\(opened.map(String.init) ?? "none") frames=\(frames) frameMs=\(String(format: "%.2f", frameMs)) hitches=\(hitches) hitchMs=\(String(format: "%.1f", hitchMs)) hitchRatio=\(String(format: "%.1f", ratio)) mainBusyMs=\(String(format: "%.0f", busy)) problems=\(bad.count) events=\(events)")
        for p in bad {
            record("NEWTAB_TRANSITION_PROBLEM appearance=\(a) frame=\(p["frame"] ?? "-") t=\(p["t"] ?? "-") marker=\(p["marker"] ?? "-") kind=\(p["kind"] ?? "-") amount=\(p["amount"] ?? "-")")
        }
        XCTAssertNotNil(opened, "the new tab opened")
        XCTAssertTrue(events.keys.contains { $0.hasPrefix("bound:") }, "the Mac's tab took the new tab over within the trace")
        XCTAssertTrue(typing, "the new terminal is focused, the keyboard up")
        XCTAssertEqual(bad.count, 0, "no frame of the new tab's page, terminal or key row jumped, swapped, popped, moved twice or was empty")
    }

    /// Every row of the New Tab menu shows its whole title (the app compares each title's height with
    /// the height it needs at its width, `MenuTitleFit`), and the menu fits the screen.
    @MainActor
    private func menuTitles(appearance a: String, size: String?) throws {
        var extra = ["-devswitch.tabs.newTabMenu", "on"]
        if let size { extra += ["-UIPreferredContentSizeCategoryName", size] }
        let app = open(appearance: a, extra: extra)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(rollToMenu(app, center: center, menu: menu), "the New Tab menu opens")
        pause(0.8)
        let name = "\(a)-menu-\(size.map { $0.replacingOccurrences(of: "UICTContentSizeCategory", with: "") } ?? "default")"
        shot(app, name)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.newTabMenu.'")).allElementsBoundByIndex
        XCTAssertFalse(rows.isEmpty, "the menu has rows")
        let screen = app.frame
        for row in rows {
            let value = row.value as? String ?? "-"
            record("NEWTAB_MENU_ROW appearance=\(a) size=\(size ?? "default") id=\(row.identifier) label=\(row.label) value=\(value) frame=\(row.frame)")
            XCTAssertEqual(value, "fits", "\(row.label) is drawn whole at \(size ?? "the default size")")
            if row.isHittable {
                XCTAssertGreaterThanOrEqual(row.frame.minX, screen.minX - 0.5, "\(row.label) inside the screen")
                XCTAssertLessThanOrEqual(row.frame.maxX, screen.maxX + 0.5, "\(row.label) inside the screen")
            }
        }
        let choose = app.buttons["tabs.newTabMenu.agent-choose"]
        XCTAssertTrue(choose.exists, "New Agent Chat With… is offered")
        XCTAssertEqual(choose.label, "New Agent Chat With…")
    }

    // MARK: Helpers

    @MainActor
    private func open(appearance: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"] + extra
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    private func fling(_ center: XCUICoordinate, dx: CGFloat = -120) {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: dx, dy: 0)),
                     withVelocity: 2000, thenHoldForDuration: 0)
    }

    private func rollToMenu(_ app: XCUIApplication, center: XCUICoordinate, menu: XCUIElement) -> Bool {
        var tries = 0
        while !menu.exists, tries < 10 {
            fling(center)
            _ = menu.waitForExistence(timeout: 1.2)
            tries += 1
        }
        return menu.exists
    }

    private var lines: [String] = []

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    private func attach(_ text: String, _ name: String) {
        let a = XCTAttachment(string: text)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    override func tearDown() {
        if !lines.isEmpty { attach(lines.joined(separator: "\n"), "newtab-transition-measurements") }
        super.tearDown()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("NEWTAB_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "newtab-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
