import XCTest

/// Scrolling a phone browser tab over an agent's image-heavy report (Aziz, 2026-12-19: "opening a
/// browser tab on phone and scrolling experiences some hitches"). The report is a Mac `file:` page
/// read over the link and loaded in the phone's own WebKit (`-cmux-mobile-browser-placement
/// imagereport`, Open New Pages: On iPhone), with 20 large inline PNG screenshots, a video
/// placeholder and a table. Flings it down and back up and records the scroll's hitches and the
/// app's CPU (`cmux-next-ios-sim.sh test ui=BrowserImageReportScrollUITests`; add `profile` for a
/// Time Profiler trace of the run).
final class BrowserImageReportScrollUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testFlingingTheImageReportScrollsWithoutHitches() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-placement", "imagereport", "-cmuxMobile.settings.browserOpenDefault", "phone",
                                "-cmux-mobile-gallery-appearance", "dark", "-cmuxMobile.settings.appearance", "dark"]
        app.launch()

        let page = app.descendants(matching: .any)["browser.native"]
        XCTAssertTrue(page.waitForExistence(timeout: 30), "the phone's page\n\(app.debugDescription)")
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 30), "the report's web view\n\(app.debugDescription)")
        XCTAssertTrue(web.staticTexts["Mac app icon"].waitForExistence(timeout: 60), "the report loaded\n\(app.debugDescription)")
        // Its pictures decoded once, so every iteration scrolls the same page.
        for _ in 0..<4 { web.swipeUp(velocity: .fast) }
        for _ in 0..<4 { web.swipeDown(velocity: .fast) }
        attach(app, "1-report-top")

        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTCPUMetric(application: app)], options: options) {
            web.swipeUp(velocity: .fast)
            web.swipeUp(velocity: .fast)
            web.swipeUp(velocity: .fast)
            web.swipeDown(velocity: .fast)
            web.swipeDown(velocity: .fast)
            web.swipeDown(velocity: .fast)
        }
        attach(app, "2-after-scrolls")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
