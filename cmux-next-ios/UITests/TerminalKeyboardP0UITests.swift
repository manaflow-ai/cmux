import XCTest

/// Keyboard P0 (Aziz's phone, build 008ef517, 2026-12-04): on a terminal tab the keyboard never came
/// up and taps on the terminal did nothing. Two causes were found: `TerminalTabHost.expose` turned a
/// page's touches off while its composer or terminal held the keyboard (iOS resigns a first
/// responder inside a view whose interaction goes off), and a window-wide `endEditing` in
/// `TerminalViewController.hideKeyboard`.
///
/// Each test is one cell: a fresh launch on the paged strip (`CMUX_MOBILE_MOCK_STRIP`, three
/// generated tabs: terminal `t-strip-g0`, agent `t-strip-g1`, terminal `t-strip-g2`), an arrival,
/// then one way in to the keyboard. Arrivals: the workspace opened from the list, strip flings,
/// chip taps, the quick slide's dock, New Tab > New Terminal, the background and back, the tab grid
/// and back, the tab menu, and a cold launch that restores the workspace (most with the keyboard up
/// before, as it is while one types). A cell passes when the keyboard comes up and the letters typed
/// on it reach the terminal (the mock shell's received bytes) or the composer (its field's value).
/// Every step logs one `CMUX_KBD_P0` line with the app's probe (`-cmux-kbd-p0-probe`, label
/// `kbd.p0.probe`): TabsKit's `swiping`, `menuOpen`, `editing`, `pageInteractive`, each live page's
/// `isInteractive`, the first responder, the first of its superviews with touches off, the view a
/// tap on the page reaches, and the keyboard. The lines and a screenshot per step are attached.
final class TerminalKeyboardP0UITests: XCTestCase {
    override func setUp() {
        // Every step is logged and shot even after one fails (the broken build's frames).
        continueAfterFailure = true
    }

    // MARK: Cells

    /// Tap the terminal's rows on the tab the workspace opened on.
    @MainActor
    func testCell1TapTerminal() throws {
        let app = open(cell: "c1-tap-terminal")
        step(app, "arrived")
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// Tap the composer's field.
    @MainActor
    func testCell2TapComposer() throws {
        let app = open(cell: "c2-tap-composer")
        step(app, "arrived")
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(cell): the composer field\n\(app.debugDescription)")
        mark("tap-composer")
        field.tap()
        check(app, typing: "pwd", into: .composer)
    }

    /// The key row's keyboard key.
    @MainActor
    func testCell3KeyRowKeyboardKey() throws {
        let app = open(cell: "c3-keyboard-key")
        step(app, "arrived")
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        XCTAssertTrue(key.waitForExistence(timeout: 10), "\(cell): the key row's keyboard key\n\(app.debugDescription)")
        mark("tap-keyboard-key")
        key.tap()
        check(app, typing: "cd", into: .either)
    }

    /// Two strip flings (terminal, agent, terminal), then a tap on the terminal.
    @MainActor
    func testCell4AfterTabSwitch() throws {
        let app = open(cell: "c4-tab-switch")
        step(app, "arrived")
        // The keyboard up on the first tab, as it is when one switches while typing.
        tapTerminal(app)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 4)
        dismissKeyboardTip(app)
        step(app, "first-tab-keyboard")
        for n in 1...2 {
            mark("fling-\(n)")
            fling(app)
            pause(1.2)
            step(app, "after-fling-\(n)")
        }
        XCTAssertEqual(activeID(app), "t-strip-g2", "\(cell): two flings land on the second terminal")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// The quick slide's dock: hold the strip, slide to the second terminal, lift; then a tap on it.
    @MainActor
    func testCell5AfterQuickSlide() throws {
        let app = open(cell: "c5-quick-slide")
        step(app, "arrived")
        let strip = app.descendants(matching: .any)["tabs.strip"]
        // The dock's entries: the three tabs, then New Tab (`QuickSlideGeometry`).
        let count: CGFloat = 4
        let viewport = app.frame.width - 32
        let length = max(viewport, count * 16)
        let target = 16 + 2.5 * length / count
        let origin = app.coordinate(withNormalizedOffset: .zero)
        mark("quick-slide-hold")
        origin.withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).press(
            forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: target, dy: strip.frame.midY)),
            withVelocity: 400, thenHoldForDuration: 0.8)
        mark("quick-slide-lift")
        pause(1.5)
        step(app, "landed")
        XCTAssertEqual(activeID(app), "t-strip-g2", "\(cell): the dock landed on the second terminal")
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// New Tab > New Terminal: the new terminal takes the keyboard; then down, and a tap on it.
    @MainActor
    func testCell6AfterNewTabNewTerminal() throws {
        let app = open(cell: "c6-new-terminal")
        step(app, "arrived")
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        var tries = 0
        while !menu.exists, tries < 8 {
            mark("fling-to-new-tab-\(tries)")
            fling(app)
            _ = menu.waitForExistence(timeout: 1.2)
            tries += 1
        }
        step(app, "new-tab-menu")
        let row = app.buttons["tabs.newTabMenu.terminal"]
        XCTAssertTrue(row.exists, "\(cell): the New Tab menu's New Terminal\n\(app.debugDescription)")
        guard row.exists else { return finish(app) }
        mark("pick-new-terminal")
        row.tap()
        // The pick opens the tab ready to type (#73955); the Mac's tab takes it over a moment later.
        let raised = app.keyboards.firstMatch.waitForExistence(timeout: 4)
        pause(2.5)
        step(app, "new-terminal-open")
        record("CMUX_KBD_P0_SOFT cell=\(cell) newTerminalRaisedKeyboard=\(raised) keyboardAfterTakeover=\(app.keyboards.count > 0)")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// Keyboard up, the app to the background and back, then a tap on the terminal.
    @MainActor
    func testCell7AfterBackgroundForeground() throws {
        let app = open(cell: "c7-background")
        keyboardUpFirst(app)
        mark("home")
        XCUIDevice.shared.press(.home)
        pause(2)
        mark("activate")
        app.activate()
        pause(2)
        step(app, "foreground")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// Chip taps (the strip's next chip, twice) to the second terminal, then a tap on it.
    @MainActor
    func testCell8AfterChipTaps() throws {
        let app = open(cell: "c8-chip-taps")
        keyboardUpFirst(app)
        for id in ["t-strip-g1", "t-strip-g2"] {
            let chip = app.buttons["tabs.strip.chip.\(id)"].firstMatch
            mark("tap-chip-\(id)")
            if chip.exists { chip.tap() } else { fling(app) }
            pause(1.4)
            step(app, "after-chip-\(id)")
        }
        XCTAssertEqual(activeID(app), "t-strip-g2", "\(cell): the chip taps land on the second terminal")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// Keyboard up, the tab grid (Tabs) and back (Done), then a tap on the terminal.
    @MainActor
    func testCell9AfterTabGrid() throws {
        let app = open(cell: "c9-tab-grid")
        keyboardUpFirst(app)
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 5), "\(cell): the Tabs button\n\(app.debugDescription)")
        mark("open-grid")
        tabs.tap()
        pause(1.5)
        step(app, "grid")
        let done = app.buttons["tabs.overview.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5), "\(cell): the grid's Done\n\(app.debugDescription)")
        mark("grid-done")
        if done.exists { done.tap() }
        pause(1.5)
        step(app, "back-from-grid")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// Keyboard up, the active chip's tab menu opened and closed, then a tap on the terminal.
    @MainActor
    func testCell10AfterTabMenu() throws {
        let app = open(cell: "c10-tab-menu")
        keyboardUpFirst(app)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        mark("tap-active-chip")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
        pause(1.2)
        step(app, "tab-menu")
        mark("close-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        pause(1.0)
        step(app, "menu-closed")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// A cold launch that restores the workspace (no `-cmux-mobile-no-restore`), then a tap on the terminal.
    @MainActor
    func testCell11AfterColdRestore() throws {
        let first = open(cell: "c11-cold-restore")
        keyboardUpFirst(first)
        mark("terminate")
        first.terminate()
        let app = XCUIApplication()
        configure(app, restore: true)
        mark("relaunch")
        app.launch()
        app.passFirstRunSetup()
        if !app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 15) {
            record("CMUX_KBD_P0_SOFT cell=\(cell) restoredIntoWorkspace=false")
            let row = app.buttons["workspace.row.ws-strip"]
            if row.waitForExistence(timeout: 20) { row.tap() }
        }
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 15), "\(cell): the restored terminal page")
        pause(1.5)
        step(app, "restored")
        dismissKeyboard(app)
        tapTerminal(app)
        check(app, typing: "ls", into: .terminal)
    }

    /// The keyboard up on the first terminal before the arrival, as it is while one types.
    @MainActor
    private func keyboardUpFirst(_ app: XCUIApplication) {
        step(app, "arrived")
        tapTerminal(app)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 4)
        dismissKeyboardTip(app)
        step(app, "first-tab-keyboard")
    }

    /// The system keyboard's one-time "Speed up your typing" tip covers the keys: put it away.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        let next = app.buttons["Continue"].firstMatch
        if next.waitForExistence(timeout: 1.0), next.isHittable {
            mark("keyboard-tip-continue")
            next.tap()
            pause(0.5)
        }
    }

    // MARK: Steps

    private enum Target: String { case terminal, composer, either }

    /// The keyboard comes up, and letters typed on it reach `target`.
    @MainActor
    private func check(_ app: XCUIApplication, typing token: String, into target: Target) {
        let keyboard = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        dismissKeyboardTip(app)
        step(app, "keyboard-\(keyboard ? "up" : "missing")")
        var typed = false
        var reached = "none"
        if keyboard {
            typed = typeKeys(app, token)
            pause(0.8)
            let shell = (probe(app)["typed"] as? String ?? "").lowercased()
            let field = (app.textViews["terminal.composer.field"].value as? String ?? "").lowercased()
            if shell.contains(token) { reached = "terminal" } else if field.contains(token) { reached = "composer" }
            if target == .composer, reached == "composer" {
                // Sent from the composer, it reaches the shell too.
                let send = app.buttons["terminal.composer.send"]
                if send.exists, send.isEnabled { send.tap() }
                pause(0.8)
                if (probe(app)["typed"] as? String ?? "").lowercased().contains(token) { reached = "composer+terminal" }
            }
        }
        step(app, "typed-\(token)")
        let ok = keyboard && typed && (target == .either ? reached != "none" : reached.contains(target.rawValue))
        record("CMUX_KBD_P0_CELL cell=\(cell) result=\(ok ? "PASS" : "FAIL") keyboard=\(keyboard) typed=\(typed) reached=\(reached) want=\(target.rawValue)")
        XCTAssertTrue(keyboard, "\(cell): the keyboard came up")
        XCTAssertTrue(ok, "\(cell): '\(token)' typed on the keyboard reached the \(target.rawValue) (reached: \(reached))")
        finish(app)
    }

    /// Taps the terminal's rows (35% down, above the key row and composer with the keyboard up).
    @MainActor
    private func tapTerminal(_ app: XCUIApplication) {
        mark("tap-terminal")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
    }

    /// Taps each letter on the software keyboard (no `typeText`: it needs XCTest to see the focus).
    @MainActor
    private func typeKeys(_ app: XCUIApplication, _ text: String) -> Bool {
        let keys = app.keyboards.firstMatch.keys
        for ch in text {
            let lower = keys[String(ch)], upper = keys[String(ch).uppercased()]
            if lower.exists { lower.tap() } else if upper.exists { upper.tap() } else { return false }
        }
        return true
    }

    @MainActor
    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.count > 0 else { return }
        mark("dismiss-keyboard")
        // Every live page has its own key row: the active page's is the hittable one.
        let key = app.descendants(matching: .any).matching(identifier: "terminal.key.keyboard").allElementsBoundByIndex
            .first { $0.isHittable }
        key?.tap()
        let down = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        record("CMUX_KBD_P0_SOFT cell=\(cell) keyboardKeyTapped=\(key != nil) keyboardWentDown=\(down)")
        step(app, "keyboard-dismissed")
    }

    /// A quick fling of the strip to the next tab.
    @MainActor
    private func fling(_ app: XCUIApplication) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)), withVelocity: 2000, thenHoldForDuration: 0)
    }

    // MARK: Launch

    private var cell = ""

    @MainActor
    private func open(cell: String) -> XCUIApplication {
        self.cell = cell
        let app = XCUIApplication()
        configure(app, restore: false)
        mark("launch")
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        mark("open-workspace")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 15), "the strip")
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 15), "the terminal page's composer")
        pause(1.5)
        return app
    }

    @MainActor
    private func configure(_ app: XCUIApplication, restore: Bool) {
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "3"
        app.launchArguments += ["-cmux-kbd-p0-probe", "-cmux-mobile-term-no-intro",
                                "-cmuxMobile.settings.appearance", "dark",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        if !restore { app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"] }
    }

    // MARK: Probe and records

    private var lines: [String] = []
    private var seenSeq = 0

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    private func now() -> String { String(format: "%.3f", Date().timeIntervalSince1970) }

    /// An action about to happen, for cutting the video.
    private func mark(_ action: String) {
        record("CMUX_KBD_P0_MARK cell=\(cell) action=\(action) t=\(now())")
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> [String: Any] {
        let element = app.descendants(matching: .any)["kbd.p0.probe"]
        guard element.exists, let data = element.label.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// One step: the probe's state and the changes since the last step, and a screenshot.
    @MainActor
    private func step(_ app: XCUIApplication, _ name: String) {
        let p = probe(app)
        let history = (p["history"] as? [String] ?? []).filter { entry in
            guard entry.hasPrefix("#"), let n = Int(entry.dropFirst().prefix { $0.isNumber }) else { return false }
            return n > seenSeq
        }
        seenSeq = p["seq"] as? Int ?? seenSeq
        for change in history { record("CMUX_KBD_P0_FLAGS cell=\(cell) \(change)") }
        record("CMUX_KBD_P0 cell=\(cell) step=\(name) t=\(now()) keyboards=\(app.keyboards.count) active=\(activeID(app) ?? "-") "
            + "typed=\(p["typed"] as? String ?? "-") state=\(p["state"] as? String ?? "no-probe")")
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "kbd-p0-\(cell)-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    @MainActor
    private func finish(_ app: XCUIApplication) {
        let a = XCTAttachment(string: lines.joined(separator: "\n"))
        a.name = "kbd-p0-\(cell)-log"
        a.lifetime = .keepAlways
        add(a)
        lines.removeAll()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
