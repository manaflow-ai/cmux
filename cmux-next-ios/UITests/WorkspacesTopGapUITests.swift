import XCTest

/// Aziz, 2026-12-21, on his iPhone (cmux INTERNAL): a large empty gap between the Workspaces search
/// field and the first section. His phone's timeline: the launch's "Connecting…" banner had just gone,
/// and the list had kept its 52 pt.
///
/// With no banner up, the list's content starts right under the search field (or the bar, with the
/// field tucked away): read from the app's DEBUG readout (`SearchDrawerLedger`), so nothing here
/// depends on which section is first. A frame of each moment is attached.
final class WorkspacesTopGapUITests: XCTestCase {
    /// The most room between the field's bottom and the list's content: the bar's own margin (10 pt).
    private static let most = 14

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testLaunchBannerGivesItsRoomBackDark() { bannerVisit("dark") }
    @MainActor func testLaunchBannerGivesItsRoomBackLight() { bannerVisit("light") }
    /// The launch on his timeline: last known rows, a banner, "Updating…" for a second, then none.
    @MainActor func testTheLaunchOnHisTimeline() {
        let app = launch("dark", demo: "banner-launch")
        XCTAssertTrue(banner(app).waitForExistence(timeout: 10), "no banner")
        attach(app, "launch-1-banner")
        XCTAssertTrue(banner(app).waitForNonExistence(timeout: 20), "the banner stayed")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        check(app, "launch-2-gone")
    }

    /// The banner goes as a pull to refresh's read answers, while the wheel's slot closes.
    @MainActor func testBannerGoesAsAPullEndsDark() { bannerGoesAsAPullEnds("dark") }
    @MainActor func testBannerGoesAsAPullEndsLight() { bannerGoesAsAPullEnds("light") }

    @MainActor
    private func bannerGoesAsAPullEnds(_ look: String) {
        let app = launch(look, demo: "banner-pull", refresh: 1.6)
        XCTAssertTrue(banner(app).waitForExistence(timeout: 10), "\(look): no banner")
        pullFieldOut(app)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        attach(app, "pull-\(look)-1-banner")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)),
                   withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(banner(app).waitForNonExistence(timeout: 10), "\(look): the pull did not answer")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        check(app, "pull-\(look)-2-gone")
    }

    @MainActor func testNoBannerDark() { check(launch("dark"), "no-banner-dark") }

    /// The field pulled out while the banner is up, and then the banner goes.
    @MainActor func testBannerGoesWithTheFieldOut() {
        let app = launch("dark", demo: "banner-visit", seconds: 8)
        XCTAssertTrue(banner(app).waitForExistence(timeout: 10), "no banner")
        pullFieldOut(app)
        attach(app, "field-out-1-banner")
        XCTAssertTrue(banner(app).waitForNonExistence(timeout: 15), "the banner stayed")
        check(app, "field-out-2-gone")
    }

    @MainActor
    private func bannerVisit(_ look: String) {
        let app = launch(look, demo: "banner-visit")
        XCTAssertTrue(banner(app).waitForExistence(timeout: 10), "\(look): no banner")
        attach(app, "visit-\(look)-1-banner")
        XCTAssertTrue(banner(app).waitForNonExistence(timeout: 10), "\(look): the banner stayed")
        check(app, "visit-\(look)-2-gone")
        pullFieldOut(app)
        check(app, "visit-\(look)-3-pulled")
    }

    // MARK: Steps

    @MainActor
    private func launch(_ look: String, demo: String? = nil, seconds: Double? = nil,
                        refresh: Double? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_SEARCH_LEDGER"] = "1"
        if let seconds { app.launchEnvironment["CMUX_MOBILE_DEMO_BANNER_SECONDS"] = "\(seconds)" }
        if let refresh { app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "\(refresh)" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", look]
        if let demo { app.launchArguments += ["-cmux-mobile-demo", demo] }
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        XCTAssertTrue(app.collectionViews["workspaces.list"].waitForExistence(timeout: 30), "the Workspaces list")
        return app
    }

    @MainActor
    private func banner(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "connection.banner").firstMatch
    }

    @MainActor
    private func pullFieldOut(_ app: XCUIApplication) {
        let list = app.collectionViews["workspaces.list"]
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)))
    }

    /// At rest with no banner: the content starts under the field or the bar, no room left over.
    @MainActor
    private func check(_ app: XCUIApplication, _ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        attach(app, name)
        let raw = app.descendants(matching: .any)["search.ledger"].value as? String ?? ""
        let record = XCTAttachment(string: raw)
        record.name = "\(name)-ledger"
        record.lifetime = .keepAlways
        add(record)
        // ms, rows, field, offset, top, list, drawn, parent, safe, bottom
        guard let last = raw.components(separatedBy: "trace=").last?.split(separator: ";").last?.split(separator: ",").compactMap({ Int($0) }),
              last.count >= 9 else { return XCTFail("\(name): no readout: \(raw)") }
        let (rows, field, offset, top, safe) = (last[1], last[2], last[3], last[4], last[8])
        print("TOP-GAP \(name) rows=\(rows) field=\(field) offset=\(offset) inset=\(top) safe=\(safe)")
        if field > 0 {
            XCTAssertLessThanOrEqual(rows - field, Self.most, "\(name): \(rows - field) pt between the search field and the list's content; \(last)")
        }
        XCTAssertEqual(top, safe, accuracy: 1, "\(name): the list keeps \(top - safe) pt of room over its content with no banner; \(last)")
        XCTAssertEqual(offset, -top, accuracy: 1, "\(name): the list rests \(-top - offset) pt off its top; \(last)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
