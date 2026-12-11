import XCTest

/// cmux#74169 on screen. Aziz, 2026-12-04: "why can't I connect to a terminal from my build rn".
/// A terminal opened from New Tab stayed on its "Connecting…" page, and Retry did nothing.
///
/// Attached means the page shows the Mac's terminal: its connecting cover is gone and the page draws
/// the Mac's grid ("80×24 · set by another device", `terminal.hostGridNote`), which only a session
/// that got the Mac's screen has. A cover that goes over a blank page is not attached.
///
/// The terminals here attach through the real attach path (`DaemonTerminalSession` and the hosts
/// around it) to an in-process Mac (`-cmux-mobile-mock-mac-terminals`, `MockMacTerminals`):
/// - `answers`: the Mac answers. A terminal picked in New Tab must attach once the Mac's tab takes
///   the local tab's place (its connecting cover goes and the Mac's screen shows).
/// - `silent`: the link carries nothing until the phone suspects it (a path that roamed and died).
///   Retry must start a new attach at once instead of waiting out the old one.
///
/// Run with the fleet step's `video` argument: the recording shows both on screen.
final class TerminalAttachUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testNewTabTerminalAttachesLight() throws { try newTabTerminalAttaches(appearance: "light") }
    @MainActor func testNewTabTerminalAttachesDark() throws { try newTabTerminalAttaches(appearance: "dark") }
    @MainActor func testRetryAttachesAtOnceOnASilentLinkLight() throws { try retryAttachesAtOnce(appearance: "light") }
    @MainActor func testRetryAttachesAtOnceOnASilentLinkDark() throws { try retryAttachesAtOnce(appearance: "dark") }

    /// The Mac's tab comes 5 s after the pick (`-cmux-mobile-mock-create-delay`), so the takeover is on
    /// screen and the local tab is still there when the test reads it (XCUI's tap and query can take
    /// over 2 s on a loaded simulator host).
    @MainActor
    private func newTabTerminalAttaches(appearance a: String) throws {
        let app = open(appearance: a, link: "answers", extra: ["-cmux-mobile-mock-create-delay", "5"])
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        XCTAssertTrue(rollToMenu(app, center: center), "the New Tab menu")
        let row = app.buttons["tabs.newTabMenu.terminal"]
        XCTAssertTrue(row.waitForExistence(timeout: 3), "New Tab > Terminal")
        let picked = Date()
        row.tap()
        pause(0.7)
        let local = activeID(app)
        // The local tab's page waits for the Mac: its connecting cover is up (so its going means attached).
        let waitingShown = app.descendants(matching: .any)["terminal.connecting"].exists
        shot(app, "\(a)-newtab-terminal-local")
        // The Mac's tab takes the local tab's place.
        var bound: String?
        while bound == nil, Date().timeIntervalSince(picked) < 15 {
            if let id = activeID(app), !id.hasPrefix("pending-") { bound = id } else { pause(0.2) }
        }
        let boundMs = Int(Date().timeIntervalSince(picked) * 1000)
        // Off the keyboard, so the page's rows show.
        dismissKeyboard(app)
        // Milliseconds from the pick until the page showed the Mac's terminal, nil when it never did.
        let ms = waitAttached(app, timeout: 8).map { _ in Int(Date().timeIntervalSince(picked) * 1000) }
        let coverGone = !app.descendants(matching: .any)["terminal.connecting"].exists
        pause(1.0)
        shot(app, "\(a)-newtab-terminal-bound")
        tree(app, "\(a)-newtab-terminal-bound")
        record("CMUX_TERMINAL_ATTACH appearance=\(a) case=new-tab local=\(local ?? "none") waitingShown=\(waitingShown) bound=\(bound ?? "none") boundMs=\(boundMs) coverGone=\(coverGone) attachedMs=\(ms.map(String.init) ?? "never") note=\(gridNote(app) ?? "none")")
        XCTAssertTrue(local?.hasPrefix("pending-") ?? false, "the terminal opened here at once")
        XCTAssertTrue(waitingShown, "the local tab's page showed its connecting cover while it waited")
        XCTAssertNotNil(bound, "the Mac's tab took the local tab's place")
        XCTAssertNotNil(ms, "the terminal attached after the takeover (the page shows the Mac's terminal)")
    }

    /// The zsh tab's attach waits on a silent link: its composer says "Connecting to Demo Mac… · Retry"
    /// after 10 s (`QuietStatusGate`); Retry attaches it at once. "At once" is measured from the tap
    /// to the test seeing the attached page, so it includes XCUI's own tap and query time (about 4 s
    /// on a loaded fleet host, while the recording shows the page attached within a frame of the tap).
    /// The bound is the silent attach's own deadline (`DaemonClient.defaultDeadline`, 15 s) halved:
    /// without the fix nothing attaches before it, with it the attach does not wait on it.
    @MainActor
    private func retryAttachesAtOnce(appearance a: String) throws {
        let app = open(appearance: a, link: "silent")
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        // One fling pages one chip (PagedTabStripUITests); a chip's tap target can be stale on iOS 27.2.
        let order = chipIDs(app)
        var tries = 0
        while let now = activeID(app), now != "t-strip-zsh", tries < 8,
              let at = order.firstIndex(of: now), let to = order.firstIndex(of: "t-strip-zsh") {
            _ = fling(center, dx: at < to ? -120 : 120)
            pause(0.9)
            tries += 1
        }
        XCTAssertEqual(activeID(app), "t-strip-zsh", "on the zsh tab")
        let shown = Date()
        let retry = app.buttons["terminal.retry"]
        let offered = retry.waitForExistence(timeout: 20)
        let offeredMs = Int(Date().timeIntervalSince(shown) * 1000)
        let waitingShown = app.descendants(matching: .any)["terminal.connecting"].exists
        shot(app, "\(a)-retry-offered")
        XCTAssertTrue(offered, "the composer offers Retry while the attach waits\n\(app.debugDescription)")
        XCTAssertTrue(waitingShown, "the page shows its connecting cover while the attach waits")
        let tapped = Date()
        retry.tap()
        let attached = waitAttached(app, timeout: 10) != nil
        let attachedMs = Int(Date().timeIntervalSince(tapped) * 1000)
        pause(1.0)
        shot(app, "\(a)-retry-attached")
        tree(app, "\(a)-retry-attached")
        record("CMUX_TERMINAL_ATTACH appearance=\(a) case=retry-silent offeredMs=\(offeredMs) attached=\(attached) retryToAttachedMs=\(attached ? String(attachedMs) : "never") note=\(gridNote(app) ?? "none")")
        XCTAssertTrue(attached, "Retry attached the terminal")
        XCTAssertLessThanOrEqual(attachedMs, 7500, "at once, not after the silent attach's 15 s deadline")
        XCTAssertFalse(retry.exists, "the Retry line went with the attach")
    }

    // MARK: Helpers

    @MainActor
    private func open(appearance: String, link: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", link] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    /// The active terminal page shows the Mac's terminal: its connecting cover is gone and it draws
    /// the Mac's grid note (only the interactive page is in the accessibility tree). Seconds waited,
    /// or nil when it never did.
    private func waitAttached(_ app: XCUIApplication, timeout: TimeInterval) -> TimeInterval? {
        let cover = app.descendants(matching: .any)["terminal.connecting"]
        let start = Date()
        while cover.exists || gridNote(app) == nil {
            if Date().timeIntervalSince(start) > timeout { return nil }
            pause(0.1)
        }
        return Date().timeIntervalSince(start)
    }

    /// The page's note of the Mac's grid ("80×24 · set by another device"), nil when it shows none.
    private func gridNote(_ app: XCUIApplication) -> String? {
        let note = app.descendants(matching: .any)["terminal.hostGridNote"]
        guard note.exists else { return nil }
        let label = note.label
        return label.isEmpty ? "shown" : label
    }

    private func chipIDs(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    /// The accessibility tree at this moment, kept with the run (what the page held when it was shot).
    private func tree(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(string: app.debugDescription)
        a.name = "tree-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    private func fling(_ center: XCUICoordinate, dx: CGFloat = -120) -> Date {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: dx, dy: 0)),
                     withVelocity: 2000, thenHoldForDuration: 0)
        return Date()
    }

    private func rollToMenu(_ app: XCUIApplication, center: XCUICoordinate) -> Bool {
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        var tries = 0
        while !menu.exists, tries < 10 {
            _ = fling(center)
            _ = menu.waitForExistence(timeout: 1.2)
            tries += 1
        }
        return menu.exists
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.count > 0 else { return }
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        if key.exists, key.isHittable { key.tap() }
        pause(0.4)
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    private var lines: [String] = []

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    override func tearDown() {
        if !lines.isEmpty {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "attach-measurements"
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
        a.name = "attach-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
