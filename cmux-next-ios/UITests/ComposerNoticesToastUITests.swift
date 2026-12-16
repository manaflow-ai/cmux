import UIKit
import XCTest

/// Aziz, 2026-12-04, on a terminal tab: "no reconnecting or mini-notifications should appear here in
/// the composer bar, move everything to the top overlaying toast". His screenshot had "Connecting
/// to Demo Mac… · Retry" between the key row and the Message field.
///
/// For each tab kind and appearance: the page's notice is the top toast (above the dock, in the
/// screen's top third), the key row and the composer stay where they were with it up, its button
/// works (Retry), and it goes once the link is back. Each step saves a frame: on the tree before the
/// move the notice sits in the dock and the first frame shows it there.
///
/// Scenes: `ws-terminal-reattach` (the terminal's reconnect line with Retry) and the `page-notice-*`
/// scenes (DemoDriver+PageNotices.swift: the terminal with its Mac offline, the agent tab losing its
/// Mac and coming back, the agent tab's send that was not sent). Run with the step's `video` argument.
///
/// The connection lines wait the link's grace, about 3-4 s (Aziz, 2026-12-04: "only after a grace
/// period of about 3–4 s, so short blips show nothing"): each scene drops its link at an instant
/// this test picks (`CMUX_MOBILE_DEMO_DROP_AT`), and ``assertGrace`` checks nothing shows for the
/// first 3 s and the line shows by 5.5 s, with frames at the drop, just before 3 s and once it shows
/// (`…-grace-2900ms`). A run whose looks came too slowly to see the grace's end launches once more
/// (``throughGrace``).
final class ComposerNoticesToastUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testTerminalReconnectLineIsTheTopToastLight() throws { try terminalReconnect(dark: false) }
    @MainActor func testTerminalReconnectLineIsTheTopToastDark() throws { try terminalReconnect(dark: true) }
    @MainActor func testTerminalOfflineLineIsTheTopToastLight() throws { try terminalOffline(dark: false) }
    @MainActor func testTerminalOfflineLineIsTheTopToastDark() throws { try terminalOffline(dark: true) }
    @MainActor func testAgentConnectionLineIsTheTopToastLight() throws { try agentConnection(dark: false) }
    @MainActor func testAgentConnectionLineIsTheTopToastDark() throws { try agentConnection(dark: true) }
    @MainActor func testAgentRefusedSendIsTheTopToastLight() throws { try agentRefused(dark: false) }
    @MainActor func testAgentRefusedSendIsTheTopToastDark() throws { try agentRefused(dark: true) }
    /// The largest accessibility text size: the toast grows and stays at the top; the dock stays.
    @MainActor func testTerminalReconnectLineIsTheTopToastLargestText() throws { try terminalReconnect(dark: false, large: true) }
    @MainActor func testAgentRefusedSendIsTheTopToastLargestTextDark() throws { try agentRefused(dark: true, large: true) }

    // MARK: Terminal

    /// "Reconnecting to Demo Mac… · Retry" after the link's grace; Retry attaches and it goes.
    @MainActor private func terminalReconnect(dark: Bool, large: Bool = false) throws {
        let look = (dark ? "dark" : "light") + (large ? "-largest-text" : "")
        let (app, dock, line) = try throughGrace("terminal-reconnect-\(look)", line: "terminal.connectionLine",
                                                 dock: { try self.terminalDock($0, $1) }) { dropAt in
            launch("ws-terminal-reattach", dark: dark, large: large, dropAt: dropAt)
        }
        defer { app.terminate() }
        XCTAssertTrue(line.waitForExistence(timeout: 25), "\(look): the reconnect line shows past the link's grace\n\(app.debugDescription)")
        pause(0.6) // the toast fades in: its frame shows it settled
        shot(app, "terminal-reconnect-\(look)-1-showing")
        assertTopToast(app, line, above: dock, "terminal reconnect \(look)")
        // VoiceOver reads the line's words: with a button the banner is a container, so the words
        // are its text element's, beside Retry.
        let words = line.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Reconnecting to Demo Mac")).firstMatch
        XCTAssertTrue(words.exists, "\(look): VoiceOver reads the line's words\n\(line.debugDescription)")
        let retry = app.buttons["terminal.retry"].firstMatch
        XCTAssertTrue(retry.exists, "\(look): Retry is the toast's button")
        XCTAssertLessThan(retry.frame.maxY, dock.control.minY, "\(look): Retry sits in the toast, not the dock")
        retry.tap()
        XCTAssertTrue(gone(line, within: 10), "\(look): the line goes once the terminal is back")
        pause(0.8)
        shot(app, "terminal-reconnect-\(look)-2-gone")
        assertDockUnmoved(app, dock, "terminal reconnect \(look) after")
    }

    /// "Demo Mac is offline · Retry", no spinner, after the link's grace; Retry attaches and it goes.
    @MainActor private func terminalOffline(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let (app, dock, line) = try throughGrace("terminal-offline-\(look)", line: "terminal.connectionLine",
                                                 dock: { try self.terminalDock($0, $1) }) { dropAt in
            launch("page-notice-terminal-offline", dark: dark, dropAt: dropAt)
        }
        defer { app.terminate() }
        XCTAssertTrue(line.waitForExistence(timeout: 25), "\(look): the offline line shows\n\(app.debugDescription)")
        pause(0.6) // the toast fades in: its frame shows it settled
        shot(app, "terminal-offline-\(look)-1-showing")
        assertTopToast(app, line, above: dock, "terminal offline \(look)")
        XCTAssertTrue(app.staticTexts["Demo Mac is offline"].firstMatch.exists, "\(look): in plain words")
        let retry = app.buttons["terminal.retry"].firstMatch
        XCTAssertTrue(retry.exists, "\(look): Retry is the toast's button")
        retry.tap()
        XCTAssertTrue(gone(line, within: 10), "\(look): the line goes once the terminal is back")
        pause(0.8)
        shot(app, "terminal-offline-\(look)-2-gone")
        assertDockUnmoved(app, dock, "terminal offline \(look) after")
    }

    // MARK: Agent chat

    /// The agent tab loses its Mac: "Connecting to Demo Mac… · Retry" past the link's grace; Retry
    /// brings the Mac back and it goes.
    @MainActor private func agentConnection(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let (app, dock, line) = try throughGrace("agent-connection-\(look)", line: "agentChat.connectionLine",
                                                 dock: { try self.agentDock($0, $1) }) { dropAt in
            launch("page-notice-agent", dark: dark, env: ["CMUX_MOBILE_DEMO_RECONNECT_SECONDS": "18"], dropAt: dropAt)
        }
        defer { app.terminate() }
        XCTAssertTrue(line.waitForExistence(timeout: 25), "\(look): the chat's connection line shows past the link's grace\n\(app.debugDescription)")
        pause(0.6) // the toast fades in: its frame shows it settled
        shot(app, "agent-connection-\(look)-1-showing")
        assertTopToast(app, line, above: dock, "agent connection \(look)")
        let retry = app.buttons["agentChat.retry"].firstMatch
        XCTAssertTrue(retry.exists, "\(look): Retry is the toast's button\n\(app.debugDescription)")
        XCTAssertLessThan(retry.frame.maxY, dock.control.minY, "\(look): Retry sits in the toast, not the dock")
        retry.tap()
        XCTAssertTrue(gone(line, within: 10), "\(look): the line goes once the Mac is back")
        pause(0.8)
        shot(app, "agent-connection-\(look)-2-gone")
        assertDockUnmoved(app, dock, "agent connection \(look) after")
    }

    /// The agent tab's send that was not sent: said at once at the top (the person is waiting on it); a
    /// swipe up dismisses it.
    @MainActor private func agentRefused(dark: Bool, large: Bool = false) throws {
        let look = (dark ? "dark" : "light") + (large ? "-largest-text" : "")
        let app = launch("page-notice-agent-error", dark: dark, large: large)
        defer { app.terminate() }
        let note = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Send again when it's back")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 20), "\(look): the refused send says so\n\(app.debugDescription)")
        pause(0.6)
        let dock = try agentDock(app, "agent-refused-\(look)")
        shot(app, "agent-refused-\(look)-1-showing")
        assertTopToast(app, note, above: dock, "agent refused \(look)")
        note.swipeUp()
        XCTAssertTrue(gone(note, within: 5), "\(look): a swipe up dismisses it")
        pause(0.8)
        shot(app, "agent-refused-\(look)-2-gone")
        assertDockUnmoved(app, dock, "agent refused \(look) after")
    }

    // MARK: Checks

    struct Dock {
        let control: CGRect
        let field: CGRect
    }

    /// The terminal page's dock: its Control key and composer field, on screen.
    @MainActor private func terminalDock(_ app: XCUIApplication, _ name: String) throws -> Dock {
        let control = app.buttons["terminal.key.control"].firstMatch
        let field = app.textViews["terminal.composer.field"].firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 25), "\(name): the key row\n\(app.debugDescription)")
        XCTAssertTrue(field.waitForExistence(timeout: 5), "\(name): the composer")
        pause(0.8)
        shot(app, "\(name)-0-before")
        return Dock(control: control.frame, field: field.frame)
    }

    /// The agent tab's composer, whichever it shows: the field, or its collapsed reply button.
    @MainActor private func agentComposer(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", ["chat.composer.field", "agentChat.composer.collapsed"])).firstMatch
    }

    /// The agent tab's dock once it settled: a cold launch may show the field and then fold it to
    /// the reply button, so its frame is read once it holds still.
    @MainActor private func agentDock(_ app: XCUIApplication, _ name: String) throws -> Dock {
        let composer = agentComposer(app)
        XCTAssertTrue(composer.waitForExistence(timeout: 25), "\(name): the chat's composer\n\(app.debugDescription)")
        var place = composer.exists ? composer.frame : .zero
        for _ in 0..<12 {
            pause(0.5)
            let now = composer.exists ? composer.frame : .zero
            if now == place, now != .zero { break }
            place = now
        }
        shot(app, "\(name)-0-before")
        return Dock(control: place, field: place)
    }

    /// `notice` is the top toast: above the dock, in the screen's top third, and the dock where it was.
    @MainActor private func assertTopToast(_ app: XCUIApplication, _ notice: XCUIElement, above dock: Dock, _ what: String) {
        let window = app.windows.firstMatch.frame
        let facts = XCTAttachment(string: "\(what): notice \(notice.frame); dock control \(dock.control) field \(dock.field); window \(window)")
        facts.name = "\(what)-frames"
        facts.lifetime = .keepAlways
        add(facts)
        XCTAssertLessThan(notice.frame.maxY, dock.control.minY, "\(what): the notice sits above the dock, not in it")
        XCTAssertLessThan(notice.frame.minY, window.minY + window.height / 3, "\(what): the notice is the top toast")
        // Under the page's top bar: Back and the tab strip stay clear.
        let back = app.buttons["chevron.left"].firstMatch
        if back.exists {
            XCTAssertGreaterThanOrEqual(notice.frame.minY, back.frame.maxY - 0.5, "\(what): the notice sits under the top bar, not over it")
        }
        assertDockUnmoved(app, dock, what)
    }

    /// The key row and the composer did not move (a notice in the dock pushed the key row up).
    @MainActor private func assertDockUnmoved(_ app: XCUIApplication, _ dock: Dock, _ what: String) {
        let control = app.buttons["terminal.key.control"].firstMatch
        if control.exists, dock.control != dock.field {
            XCTAssertEqual(control.frame.minY, dock.control.minY, accuracy: 0.5, "\(what): the key row kept its place")
            XCTAssertEqual(app.textViews["terminal.composer.field"].firstMatch.frame.minY, dock.field.minY, accuracy: 0.5,
                           "\(what): the composer kept its place")
            return
        }
        let composer = agentComposer(app)
        guard composer.exists else { return }
        XCTAssertEqual(composer.frame.maxY, dock.field.maxY, accuracy: 0.5, "\(what): the composer kept its place")
        XCTAssertEqual(composer.frame.height, dock.field.height, accuracy: 0.5, "\(what): the composer kept its height")
    }

    /// How long after launch the scene's link drops: room for a cold launch to open the page and
    /// read its dock first.
    static let dropLead: TimeInterval = 25

    static func dropTime() -> Date { Date().addingTimeInterval(dropLead) }

    /// Launches a scene that drops its link at an instant this test picks, reads its dock, and checks
    /// the link's grace (``assertGrace``). A busy host can answer a look so slowly that no look lands
    /// late in the grace: that run shows neither a blip nor a bug, so the scene launches once more.
    /// A line seen before 3 s fails at once.
    @MainActor private func throughGrace(_ name: String, line id: String,
                                         dock readDock: @MainActor (XCUIApplication, String) throws -> Dock,
                                         launching: @MainActor (Date) -> XCUIApplication) throws -> (XCUIApplication, Dock, XCUIElement) {
        var attempt = 1
        while true {
            let dropAt = Self.dropTime()
            let app = launching(dropAt)
            let dock: Dock
            do { dock = try readDock(app, name) } catch { app.terminate(); throw error }
            let line = app.descendants(matching: .any)[id].firstMatch
            if assertGrace(app, line, dropAt: dropAt, name, attempt: attempt, last: attempt == 2) {
                return (app, dock, line)
            }
            app.terminate()
            attempt += 1
        }
    }

    /// The link's grace (Aziz, 2026-12-04: "only after a grace period of about 3–4 s, so short blips
    /// show nothing"): from the drop at `dropAt`, `line` does not show for the first 3 s and shows
    /// by 5.5 s. Looks are quick existence checks; frames only at the drop, just before 3 s and once
    /// it shows (a screenshot takes a second on a large phone). The drop's wall-clock time goes in
    /// the timing note, so the screen recording's clip can be cut from it.
    ///
    /// Returns false, failing nothing, when the line showed no sooner than 3 s but no look with
    /// nothing showing landed from 2.5 s on (the looks came too slowly to see the grace's end) and
    /// this is not the `last` attempt.
    @MainActor private func assertGrace(_ app: XCUIApplication, _ line: XCUIElement, dropAt: Date, _ name: String,
                                        attempt: Int = 1, last: Bool = true) -> Bool {
        guard Date() < dropAt.addingTimeInterval(-0.5) else {
            XCTFail("\(name): the page and its dock came up after the link dropped; raise dropLead (\(Self.dropLead) s)")
            return true
        }
        XCTAssertFalse(line.exists, "\(name): nothing before the drop")
        var looks: [String] = []
        var lastAbsent: TimeInterval = 0
        var shownAt: TimeInterval?
        // Planned looks, seconds after the drop; one that runs late moves the next one later.
        for planned in [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 2.9, 3.3, 3.6, 3.9, 4.2, 4.5, 4.8, 5.1, 5.5] where shownAt == nil {
            let due = dropAt.addingTimeInterval(planned)
            if due.timeIntervalSinceNow > 0 { pause(due.timeIntervalSinceNow) }
            let asked = Date().timeIntervalSince(dropAt)
            let shown = line.exists
            looks.append(String(format: "%.2f %@", asked, shown ? "showing" : "nothing"))
            if shown { shownAt = asked } else { lastAbsent = asked }
            if planned == 0.0 || planned == 2.9 || shown {
                shot(app, "\(name)-grace-\(Int((Date().timeIntervalSince(dropAt) * 1000).rounded()))ms")
            }
        }
        let facts = XCTAttachment(string: "\(name): attempt \(attempt): link dropped at \(String(format: "%.3f", dropAt.timeIntervalSince1970)) "
            + "(seconds since 1970); last look with nothing showing \(String(format: "%.2f", lastAbsent)) s after the drop; "
            + (shownAt.map { "first look showing \(String(format: "%.2f", $0)) s" } ?? "not showing by 5.5 s")
            + "; looks: " + looks.joined(separator: ", "))
        facts.name = "\(name)-grace-timing"
        facts.lifetime = .keepAlways
        add(facts)
        guard let shownAt else {
            XCTFail("\(name): the line shows by 5.5 s after the drop (the link's grace is about 3-4 s)")
            return true
        }
        XCTAssertGreaterThanOrEqual(shownAt, 3.0, "\(name): nothing for the first 3 s after the drop: a blip shows nothing")
        if shownAt >= 3.0, lastAbsent < 2.5, !last { return false }
        XCTAssertGreaterThanOrEqual(lastAbsent, 2.5, "\(name): looked late in the grace, with nothing showing")
        return true
    }

    @MainActor private func gone(_ element: XCUIElement, within seconds: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: seconds) == .completed
    }

    // MARK: Launch and frames

    @MainActor private func launch(_ demo: String, dark: Bool, large: Bool = false, env: [String: String] = [:],
                                   dropAt: Date? = nil) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let dropAt { app.launchEnvironment["CMUX_MOBILE_DEMO_DROP_AT"] = String(dropAt.timeIntervalSince1970) }
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", demo]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        return app
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds) // test: lets the page draw
    }
}
