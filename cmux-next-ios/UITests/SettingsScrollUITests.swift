import XCTest

/// T72 (Aziz, 2026-12-09: "Scrolling Settings on iOS can sometimes get hitchy and laggy with vertical
/// shifts"). Read through the app's DEBUG Settings scroll probe (`-cmux-mobile-settings-scroll-probe`,
/// `SettingsScrollProbe`), which reads the list every display frame:
///
/// - Busy Mac (`CMUX_MOBILE_STRESS_MOCK`: 84 workspaces, 12 changes a second, the rate of a Mac
///   running many agents): the Settings root's `body` must not run on the workspaces' changes. It
///   ran with every tab bar badge update, several times a second, while the person scrolled the
///   root and while a pushed page showed (its destination was built again each time), twice per
///   badge change; the frames it cost read as hitches and as the list jumping.
///
/// Each case attaches the probe's reading (frames, hitches, hitch time while scrolling, rows that
/// jumped on screen, body runs) and a frame of the page. SettingsScrollMeasureUITests records the
/// same reading in more conditions (accessibility text sizes, first open, each long page).
final class SettingsScrollUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    static let busyMac = ["CMUX_MOBILE_STRESS_MOCK": "84", "CMUX_MOBILE_STRESS_MOCK_RATE": "12"]
    /// Body runs allowed over a whole scroll pass under a busy Mac (the base ran over 100).
    static let bodyBudget = 6

    @MainActor func testRootStaysQuietWhileABusyMacUpdates() throws {
        let app = launch(env: Self.busyMac, args: [])
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        pause(2)
        let before = reading(app)
        scrollPass(app)
        let after = reading(app)
        record(app, "root-busyMac", before: before, after: after)
        XCTAssertLessThanOrEqual(try XCTUnwrap(after["bodies"]) - XCTUnwrap(before["bodies"]), Double(Self.bodyBudget),
                                 "the Settings root re-ran its body with the workspaces' changes: \(after.text)")
    }

    @MainActor func testPushedPageStaysQuietWhileABusyMacUpdates() throws {
        let app = launch(env: Self.busyMac, args: ["-cmux-mobile-settings-page", "transport"])
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 30))
        pause(2)
        let before = reading(app)
        scrollPass(app)
        let after = reading(app)
        record(app, "transport-busyMac", before: before, after: after)
        XCTAssertLessThanOrEqual(try XCTUnwrap(after["bodies"]) - XCTUnwrap(before["bodies"]), Double(Self.bodyBudget),
                                 "the Settings root (and the page it pushes) re-ran with the workspaces' changes: \(after.text)")
    }

    // MARK: Helpers

    struct Reading {
        let text: String
        let values: [String: Double]
        subscript(key: String) -> Double? { values[key] }
    }

    @MainActor private func reading(_ app: XCUIApplication) -> Reading {
        let probe = app.descendants(matching: .any)["settings.scroll.probe"].firstMatch
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "no Settings scroll probe")
        let text = (probe.value as? String) ?? ""
        var values: [String: Double] = [:]
        for pair in (text.components(separatedBy: " | ").first ?? "").split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let value = Double(parts[1]) { values[String(parts[0])] = value }
        }
        XCTAssertNotNil(values["frames"], "probe reading: \(text)")
        XCTAssertGreaterThan(values["frames"] ?? 0, 0, "the probe follows no list: \(text)")
        return Reading(text: text, values: values)
    }

    /// Four flicks down and up, then slow drags down and up.
    @MainActor private func scrollPass(_ app: XCUIApplication) {
        let list = app.collectionViews.firstMatch
        for _ in 0..<4 { list.swipeUp(velocity: .fast); pause(0.25) }
        pause(1)
        for _ in 0..<4 { list.swipeDown(velocity: .fast); pause(0.25) }
        pause(1)
        for up in [true, false] {
            for _ in 0..<5 {
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.72 : 0.32))
                let to = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.32 : 0.72))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 300, thenHoldForDuration: 0.05)
            }
            pause(1)
        }
    }

    @MainActor private func record(_ app: XCUIApplication, _ name: String, before: Reading, after: Reading) {
        let delta = ["bodies", "hitches", "hitchMs", "scrollMs", "shifts"].map { key in
            "\(key) +\(String(format: "%.1f", (after[key] ?? 0) - (before[key] ?? 0)))"
        }.joined(separator: ", ")
        let note = XCTAttachment(string: "\(name)\ndelta: \(delta)\nbefore: \(before.text)\nafter: \(after.text)")
        note.name = "settings-scroll-\(name)"
        note.lifetime = .keepAlways
        add(note)
        print("SETTINGS-SCROLL \(name) :: \(delta) :: \(after.text)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "settings-scroll-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func launch(env: [String: String], args: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", "dark", "-cmux-mobile-settings-scroll-probe"] + args
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
}
