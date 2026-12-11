import XCTest

/// Aziz, 2026-12-04: "all swipe to refreshes should have some debouncing so that there's some haptic
/// involved. so that the user gets the feeling that something was attempted".
///
/// Every pull to refresh in the app shares one pacer (`RefreshPacer`): the refresh turns for at least
/// its minimum (0.9 s, Mail's) even when the reload answers at once, and a pull arms with one light haptic
/// (the app's own wheel plays it; SwiftUI's `.refreshable` and the Feed's `UIRefreshControl` play the
/// system's). A simulator plays no haptics, so each test reads the DEBUG readout `refresh.ledger`
/// (`CMUX_MOBILE_REFRESH_LEDGER=1`): refreshes begun and ended, how long the shortest ran, the wheel's
/// arm haptics and every `UIImpactFeedbackGenerator` impact in the app.
///
/// Screens: Workspaces (the app's wheel, with an instant reload), Agent Chats (SwiftUI `.refreshable`,
/// a reload that answers at once), the Feed (`UIRefreshControl`, mock events answer at once) and
/// Settings > Devices (SwiftUI `.refreshable`). Each in light and dark; each attaches frames of the
/// pull, the turning wheel and the end, and checks that the rows did not jump.
final class RefreshHapticUITests: XCTestCase {
    /// `RefreshPacer.minimumVisible`, less a frame for the readout's rounding.
    static let minimumMs = 880

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testWorkspacesLight() { workspaces("light") }
    @MainActor func testWorkspacesDark() { workspaces("dark") }
    @MainActor func testAgentChatsLight() { agentChats("light") }
    @MainActor func testAgentChatsDark() { agentChats("dark") }
    @MainActor func testFeedLight() { feed("light") }
    @MainActor func testFeedDark() { feed("dark") }
    @MainActor func testSettingsDevicesLight() { devices("light") }
    @MainActor func testSettingsDevicesDark() { devices("dark") }

    // MARK: Screens

    /// The Workspaces list: the app's own wheel, a reload that answers at once (the rig's 0 s refresh).
    @MainActor
    private func workspaces(_ mode: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "0"
        app.launchEnvironment["CMUX_MOBILE_REFRESH_LEDGER"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", mode]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        defer { app.terminate() }
        let row = app.buttons["workspace.row.ws-cmux"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the Workspaces rows\n\(app.debugDescription)")
        sleep(1)
        attach(app, "workspaces-1-idle-\(mode)")
        let top = row.frame.minY
        // The first pull opens the search drawer above the rows (it stays), as on every list with one.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: top + 10))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 110)), withVelocity: .slow, thenHoldForDuration: 0.4)
        sleep(1)
        let rest = row.frame.minY
        let before = ledger(app)
        XCTAssertEqual(before.armed, 0, "a short pull played the arm haptic; \(before)")
        XCTAssertEqual(before.began, 0, "a short pull refreshed; \(before)")
        pullAndCheck(app, row: row, homes: [top, rest], before: before, mode: mode, screen: "workspaces", ownWheel: true)
    }

    /// Agent Chats (SwiftUI `.refreshable`): its gallery's `instant` Mac answers the first page at once.
    @MainActor
    private func agentChats(_ mode: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_REFRESH_LEDGER"] = "1"
        app.launchArguments += ["-cmux-mobile-paged-screen", "agentchats:instant", "-cmux-mobile-gallery-appearance", mode]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        let row = app.descendants(matching: .any)["agentChats.row.chat-0"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "no chats\n\(app.debugDescription)")
        sleep(1)
        attach(app, "agentchats-1-idle-\(mode)")
        pullAndCheck(app, row: row, homes: [row.frame.minY], before: ledger(app), mode: mode, screen: "agentchats", ownWheel: false)
    }

    /// The Feed (`UIRefreshControl`): mock events, whose refresh answers at once.
    @MainActor
    private func feed(_ mode: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "30"
        app.launchEnvironment["CMUX_MOBILE_REFRESH_LEDGER"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "feed",
                                "-devswitch.features.feed", "on", "-cmuxMobile.settings.appearance", mode]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        defer { app.terminate() }
        let list = app.tables["feed.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 40), "the Feed's table\n\(app.debugDescription)")
        let row = list.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'feed.row.'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the Feed's events\n\(app.debugDescription)")
        sleep(1)
        attach(app, "feed-1-idle-\(mode)")
        pullAndCheck(app, row: row, homes: [row.frame.minY], before: ledger(app), mode: mode, screen: "feed", ownWheel: false)
    }

    /// Settings > Devices (SwiftUI `.refreshable` on a settings list).
    @MainActor
    private func devices(_ mode: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_REFRESH_LEDGER"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "settings",
                                "-cmux-mobile-settings-page", "devices", "-cmuxMobile.settings.appearance", mode]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        defer { app.terminate() }
        let header = app.staticTexts["Macs"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 30), "the Devices page\n\(app.debugDescription)")
        sleep(1)
        attach(app, "devices-1-idle-\(mode)")
        pullAndCheck(app, row: header, homes: [header.frame.minY], before: ledger(app), mode: mode, screen: "devices", ownWheel: false)
    }

    // MARK: The pull

    /// One full pull, held, then let go: exactly one refresh, which ran at least the minimum though the
    /// reload answered at once; one arm haptic per pull; the rows back where they were (no jump) once it
    /// ends. The `2-refreshing` frame is the first one after the finger lifts (XCUITest returns from the
    /// drag only then); the video shows the wheel turning under the held finger.
    @MainActor
    private func pullAndCheck(_ app: XCUIApplication, row: XCUIElement, homes: [CGFloat], before: Ledger,
                              mode: String, screen: String, ownWheel: Bool) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.25)
        // Right after the finger lifts: the reload has answered, the refresh still runs.
        let during = ledger(app)
        attach(app, "\(screen)-2-refreshing-\(mode)")
        XCTAssertEqual(during.began - before.began, 1, "\(screen): the pull did not start exactly one refresh; \(during)")
        waitFor("\(screen): the refresh to end", timeout: 10) { self.ledger(app).ended - before.ended >= 1 }
        sleep(1)
        let after = ledger(app)
        attach(app, "\(screen)-3-done-\(mode)")
        XCTAssertEqual(after.began - before.began, 1, "\(screen): one pull started \(after.began - before.began) refreshes; \(after)")
        XCTAssertEqual(after.ended - before.ended, 1, "\(screen): \(after)")
        XCTAssertGreaterThanOrEqual(after.lastShownMs, Self.minimumMs,
                                    "\(screen): the refresh ran \(after.lastShownMs) ms, under the minimum; \(after)")
        XCTAssertLessThan(after.lastShownMs, 5_000, "\(screen): an instant reload ran \(after.lastShownMs) ms; \(after)")
        if ownWheel {
            XCTAssertEqual(after.armed - before.armed, 1, "\(screen): the pull played \(after.armed - before.armed) arm haptics; \(after)")
        }
        // The system's control plays its own; ours plays one. Either way the pull played at least one,
        // and no more than one per pull plus the system's.
        XCTAssertGreaterThanOrEqual(after.impacts - before.impacts, 1, "\(screen): the pull played no haptic; \(after)")
        XCTAssertLessThanOrEqual(after.impacts - before.impacts, 2, "\(screen): one pull played \(after.impacts - before.impacts) impacts; \(after)")
        let y = row.frame.minY
        XCTAssertTrue(homes.contains { abs($0 - y) < 2 }, "\(screen): the rows moved for the refresh (\(y); were at \(homes))")
        let record = XCTAttachment(string: "\(screen) \(mode): before \(before.raw) | during \(during.raw) | after \(after.raw) | row y \(y), homes \(homes)")
        record.name = "\(screen)-ledger-\(mode)"
        record.lifetime = .keepAlways
        add(record)
    }

    // MARK: Readout

    struct Ledger: CustomStringConvertible {
        var raw: String
        var began = 0, ended = 0, coalesced = 0, armed = 0, impacts = 0, lastShownMs = -1, shortestShownMs = -1
        var description: String { "ledger: \(raw)" }

        init(_ raw: String) {
            self.raw = raw
            var values: [String: Int] = [:]
            for part in raw.split(separator: " ") {
                let pair = part.split(separator: "=")
                if pair.count == 2, let value = Int(pair[1]) { values[String(pair[0])] = value }
            }
            began = values["began"] ?? 0
            ended = values["ended"] ?? 0
            coalesced = values["coalesced"] ?? 0
            armed = values["armed"] ?? 0
            impacts = values["impacts"] ?? 0
            lastShownMs = values["lastShownMs"] ?? -1
            shortestShownMs = values["shortestShownMs"] ?? -1
        }
    }

    /// The readout; before the first refresh it may not be on the window yet (all zero).
    @MainActor
    private func ledger(_ app: XCUIApplication) -> Ledger {
        let element = app.descendants(matching: .any)["refresh.ledger"]
        return Ledger(element.exists ? (element.value as? String ?? "") : "")
    }

    @MainActor
    private func waitFor(_ what: String, timeout: TimeInterval, _ condition: @escaping () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: what)], timeout: 0.2)
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
