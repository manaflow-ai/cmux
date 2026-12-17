import XCTest

/// Tim, 2026-12: a Codex lane on the phone took a message, then showed "[Detached: network]" and
/// refused every key while the session ran on the Mac. Each `detached` the Mac's daemon sent ended
/// the phone's terminal for good, and the phone wrote its own bracketed line into the terminal.
///
/// Now (``DaemonTerminalDetach``): `network`, `host-shutdown` and a stream end attach again by
/// themselves ("Reconnecting to Demo Mac…" in the page's top toast); `disconnected-by` and
/// `superseded` wait for the person ("Disconnected by Tim's iPad", "Opened in another view", with
/// Retry); a terminal that exited says "Process exited". Nothing is written into the terminal
/// (Aziz, 2026-12-17). Keys typed while detached reach the Mac after the reattach: the mock Mac's
/// shell echoes them.
///
/// The terminals attach through the real `DaemonTerminalSession` to an in-process Mac
/// (`-cmux-mobile-mock-mac-terminals answers`). The test tells that Mac when to detach by sending
/// it `!detach REASON[@BY][+HOLD]` from the composer (`-cmux-mobile-mock-mac-detach on`,
/// `MockMacTerminals`), so nothing races a timer from launch. Run with the step's `video` argument.
final class TerminalDetachReattachUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// How long a toast may take: the link's grace (3.5 s) and the tap's own time on a loaded host.
    private static let toastWait: TimeInterval = 15
    private static let reconnecting = "Reconnecting to Demo Mac…"

    @MainActor func testNetworkReattachesLight() throws { try reattaches("network", "light") }
    @MainActor func testNetworkReattachesDark() throws { try reattaches("network", "dark") }
    @MainActor func testHostShutdownReattachesLight() throws { try reattaches("host-shutdown", "light") }
    @MainActor func testHostShutdownReattachesDark() throws { try reattaches("host-shutdown", "dark") }
    @MainActor func testStreamEndReattachesLight() throws { try reattaches("none", "light") }
    @MainActor func testStreamEndReattachesDark() throws { try reattaches("none", "dark") }
    @MainActor func testDisconnectedByWaitsForRetryLight() throws { try waitsForRetry("disconnected-by@Tim's iPad", "Disconnected by Tim's iPad", "light") }
    @MainActor func testDisconnectedByWaitsForRetryDark() throws { try waitsForRetry("disconnected-by@Tim's iPad", "Disconnected by Tim's iPad", "dark") }
    @MainActor func testSupersededWaitsForRetryLight() throws { try waitsForRetry("superseded", "Opened in another view", "light") }
    @MainActor func testSupersededWaitsForRetryDark() throws { try waitsForRetry("superseded", "Opened in another view", "dark") }
    @MainActor func testTypedWhileDetachedIsSentLight() throws { try typedWhileDetached("light") }
    @MainActor func testTypedWhileDetachedIsSentDark() throws { try typedWhileDetached("dark") }
    @MainActor func testDraftSurvivesLeavingWhileDetachedLight() throws { try draftSurvivesLeaving("light") }
    @MainActor func testDraftSurvivesLeavingWhileDetachedDark() throws { try draftSurvivesLeaving("dark") }
    @MainActor func testExitedSaysProcessExitedLight() throws { try ends("exit", "Process exited", "light") }
    @MainActor func testExitedSaysProcessExitedDark() throws { try ends("exit", "Process exited", "dark") }

    // MARK: Scenarios

    /// The Mac's daemon is unreachable for 7 s after the detach (a restart): the toast says
    /// "Reconnecting…" (after the link's 3.5 s grace), then the terminal attaches by itself.
    @MainActor
    private func reattaches(_ reason: String, _ a: String) throws {
        let app = openZsh(a, reason)
        macDetaches(app, "\(reason)+9")
        let toast = toastLine(app)
        XCTAssertTrue(waitText(app, Self.reconnecting, timeout: Self.toastWait), "the toast says Reconnecting\n\(app.debugDescription)")
        shot(app, "\(a)-\(reason)-reconnecting")
        record("reason=\(reason) appearance=\(a) toast=\(Self.reconnecting)")
        XCTAssertTrue(waitGone(toast, timeout: 15), "the terminal attached again by itself (the toast went)")
        XCTAssertNotNil(waitLive(app, timeout: 5), "no connecting cover after the reattach\n\(app.debugDescription)")
        pause(0.8)
        shot(app, "\(a)-\(reason)-reattached")
    }

    /// Disconnected on purpose: the toast says who at once, with Retry; nothing reattaches by itself.
    @MainActor
    private func waitsForRetry(_ step: String, _ line: String, _ a: String) throws {
        let name = step.split(separator: "@").first.map(String.init) ?? step
        let app = openZsh(a, name)
        macDetaches(app, step)
        let toast = toastLine(app)
        XCTAssertTrue(waitText(app, line, timeout: Self.toastWait), "the toast says \(line)\n\(app.debugDescription)")
        let retry = app.buttons["terminal.retry"].firstMatch
        XCTAssertTrue(retry.exists, "Retry beside it")
        shot(app, "\(a)-\(name)-held")
        // It stays: no reattach fight with the client that took the view.
        pause(5)
        XCTAssertTrue(toast.exists && waitText(app, line, timeout: 1), "still held after 5 s")
        record("reason=\(name) appearance=\(a) toast=\(line) heldAfter5s=true")
        retry.tap()
        XCTAssertTrue(waitGone(toast, timeout: 10), "Retry took the view back")
        XCTAssertNotNil(waitLive(app, timeout: 5), "no connecting cover after Retry\n\(app.debugDescription)")
        pause(0.8)
        shot(app, "\(a)-\(name)-retried")
    }

    /// A message sent from the composer while the Mac is unreachable waits and reaches the Mac when
    /// the terminal attaches again (the Mac's shell echoes it): no "not sent", nothing lost.
    @MainActor
    private func typedWhileDetached(_ a: String) throws {
        let app = openZsh(a, "typed-while-detached")
        macDetaches(app, "network+12")
        let toast = toastLine(app)
        XCTAssertTrue(waitText(app, Self.reconnecting, timeout: Self.toastWait), "detached\n\(app.debugDescription)")
        let field = app.textViews["terminal.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the composer")
        field.tap()
        field.typeText("echo typed-while-detached")
        shot(app, "\(a)-typed-while-detached-typing")
        app.buttons["terminal.composer.send"].firstMatch.tap()
        pause(0.5)
        shot(app, "\(a)-typed-while-detached-queued")
        XCTAssertTrue(waitGone(toast, timeout: 15), "attached again")
        pause(1.5)
        XCTAssertFalse(app.descendants(matching: .any)["terminal.composer.notSent"].exists, "the message was not dropped")
        dismissKeyboard(app)
        pause(0.5)
        shot(app, "\(a)-typed-while-detached-delivered")
        record("case=typed-while-detached appearance=\(a) notSent=false")
    }

    /// Tim, 2026-12: a draft typed while detached was gone after he left the thread and came back.
    /// The draft stays in the composer across leaving the tab, coming back, and the reattach.
    @MainActor
    private func draftSurvivesLeaving(_ a: String) throws {
        let app = openZsh(a, "draft")
        macDetaches(app, "network+20")
        let toast = toastLine(app)
        XCTAssertTrue(waitText(app, Self.reconnecting, timeout: Self.toastWait), "detached\n\(app.debugDescription)")
        let draft = "draft kept while detached"
        let field = app.textViews["terminal.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the composer")
        field.tap()
        field.typeText(draft)
        dismissKeyboard(app)
        shot(app, "\(a)-draft-typed-while-detached")
        // Leave the tab and come back while still detached.
        let away = neighbor(app, of: "t-strip-zsh")
        XCTAssertNotNil(away, "a tab beside zsh\n\(app.debugDescription)")
        XCTAssertTrue(page(app, to: away ?? ""), "left the tab for \(away ?? "-")\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "\(a)-draft-left")
        XCTAssertTrue(page(app, to: "t-strip-zsh"), "came back")
        pause(1.0)
        let back = app.textViews["terminal.composer.field"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertEqual(back.value as? String, draft, "the draft is still in the composer after leaving and coming back")
        XCTAssertFalse(app.descendants(matching: .any)["terminal.composer.notSent"].exists, "no 'not sent' toast for a draft")
        shot(app, "\(a)-draft-back")
        XCTAssertTrue(waitGone(toast, timeout: 25), "attached again")
        pause(1.0)
        XCTAssertEqual(app.textViews["terminal.composer.field"].firstMatch.value as? String, draft, "the draft rides out the reattach")
        shot(app, "\(a)-draft-after-reattach")
        record("case=draft-survives-leaving appearance=\(a) kept=true")
    }

    /// The terminal's process exited on the Mac: the stream ends, the Mac says it exited, and the
    /// toast says the Mac's own "Process exited", with nothing written into the terminal.
    @MainActor
    private func ends(_ step: String, _ line: String, _ a: String) throws {
        let app = openZsh(a, step)
        macDetaches(app, step)
        XCTAssertTrue(waitText(app, line, timeout: Self.toastWait + 10), "the toast says \(line)\n\(app.debugDescription)")
        pause(0.5)
        shot(app, "\(a)-\(step)-ended")
        record("case=\(step) appearance=\(a) toast=\(line)")
    }

    // MARK: Helpers

    @MainActor
    private func openZsh(_ appearance: String, _ name: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", "answers",
                                "-cmux-mobile-mock-mac-detach", "on"]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let order = chipIDs(app)
        var tries = 0
        while let now = activeID(app), now != "t-strip-zsh", tries < 8,
              let at = order.firstIndex(of: now), let to = order.firstIndex(of: "t-strip-zsh") {
            center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: at < to ? -120 : 120, dy: 0)),
                         withVelocity: 2000, thenHoldForDuration: 0)
            pause(0.9)
            tries += 1
        }
        XCTAssertEqual(activeID(app), "t-strip-zsh", "on the zsh tab")
        XCTAssertNotNil(waitAttached(app, timeout: 15), "attached before the detach\n\(app.debugDescription)")
        shot(app, "\(appearance)-\(name)-attached")
        return app
    }

    /// Pages the tab strip to `tab` (one fling per chip). True once it is the active tab.
    private func page(_ app: XCUIApplication, to tab: String) -> Bool {
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        guard strip.exists else { return false }
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let order = chipIDs(app)
        var tries = 0
        while let now = activeID(app), now != tab, tries < 8,
              let at = order.firstIndex(of: now), let to = order.firstIndex(of: tab) {
            center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: at < to ? -120 : 120, dy: 0)),
                         withVelocity: 2000, thenHoldForDuration: 0)
            pause(0.9)
            tries += 1
        }
        if activeID(app) != tab {
            let chip = app.buttons["tabs.strip.chip.\(tab)"].firstMatch
            if chip.exists, chip.isHittable { chip.tap(); pause(0.9) }
        }
        return activeID(app) == tab
    }

    private func toastLine(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["terminal.connectionLine"].firstMatch
    }

    /// The Mac's daemon detaches this terminal: the composer sends the mock Mac its command.
    private func macDetaches(_ app: XCUIApplication, _ step: String) {
        let field = app.textViews["terminal.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the composer\n\(app.debugDescription)")
        field.tap()
        // A draft an earlier test left is kept across launches (the draft store): clear it first.
        if let left = field.value as? String, !left.isEmpty, left != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: left.count))
        }
        field.typeText("!detach \(step)")
        app.buttons["terminal.composer.send"].firstMatch.tap()
        dismissKeyboard(app)
    }

    /// Some text on screen says `text` (a toast's line is a child of its element, which says "·").
    /// Compared without apostrophes: the tree shows "Tim's" as "Tims\ ".
    private func waitText(_ app: XCUIApplication, _ text: String, timeout: TimeInterval) -> Bool {
        let plain = text.replacingOccurrences(of: "'", with: "")
        let match = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", text, plain)).firstMatch
        let words = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", String(plain.prefix(14)))).firstMatch
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if match.exists || words.exists { return true }
            pause(0.1)
        }
        return false
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let start = Date()
        while element.exists {
            if Date().timeIntervalSince(start) > timeout { return false }
            pause(0.1)
        }
        return true
    }

    /// The page shows the Mac's terminal: no connecting cover, and the Mac's grid note.
    private func waitAttached(_ app: XCUIApplication, timeout: TimeInterval) -> TimeInterval? {
        let cover = app.descendants(matching: .any)["terminal.connecting"].firstMatch
        let note = app.descendants(matching: .any)["terminal.hostGridNote"].firstMatch
        let start = Date()
        while cover.exists || !note.exists {
            if Date().timeIntervalSince(start) > timeout { return nil }
            pause(0.1)
        }
        return Date().timeIntervalSince(start)
    }

    /// The page shows a terminal and no connecting cover (after a reattach the phone may own
    /// the grid, so the Mac's grid note is not shown).
    private func waitLive(_ app: XCUIApplication, timeout: TimeInterval) -> TimeInterval? {
        let cover = app.descendants(matching: .any)["terminal.connecting"].firstMatch
        let start = Date()
        while cover.exists {
            if Date().timeIntervalSince(start) > timeout { return nil }
            pause(0.1)
        }
        return Date().timeIntervalSince(start)
    }

    /// The chip next to `tab` in the strip's order.
    private func neighbor(_ app: XCUIApplication, of tab: String) -> String? {
        let order = chipIDs(app)
        guard let at = order.firstIndex(of: tab) else { return nil }
        return at + 1 < order.count ? order[at + 1] : (at > 0 ? order[at - 1] : nil)
    }

    private func chipIDs(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.count > 0 else { return }
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        if key.exists, key.isHittable { key.tap() }
        pause(0.4)
    }

    private var lines: [String] = []

    private func record(_ line: String) {
        print("CMUX_DETACH_REATTACH \(line)")
        lines.append(line)
    }

    override func tearDown() {
        if !lines.isEmpty {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "detach-measurements"
            a.lifetime = .keepAlways
            add(a)
        }
        super.tearDown()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "detach-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
