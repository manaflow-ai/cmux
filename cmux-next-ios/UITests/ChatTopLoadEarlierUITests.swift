import XCTest

/// Aziz, 2026-12-17 (T113): at the top of the only page loaded, an empty block under the header and
/// nothing to load more with. Jump to top rests on the oldest turn this phone holds and reads nothing above
/// the reader, and nothing else asks: the block above the first turn stayed empty until a drag.
///
/// The chat's bench jumps to the top of a long chat whose older pages are on its Mac (`jumptop`), then rests.
/// At rest the top offers "Load earlier messages"; a tap reads the page before.
final class ChatTopLoadEarlierUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheTopAfterJumpToTopOffersLoadEarlier() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "3"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_HISTORY"] = "300"
        app.launchEnvironment["CMUX_MOBILE_STRESS_STREAM"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_RICH"] = "hosted"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_PASSES"] = "jumptop"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_EDGE_S"] = "2"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["chat-bench-top"].waitForExistence(timeout: 90), "the bench ended\n\(app.debugDescription)")

        let load = app.buttons["agentChat.loadEarlier"]
        let offered = load.waitForExistence(timeout: 5) && load.isHittable
        let atTop = XCTAttachment(screenshot: app.screenshot())
        atTop.name = "top-after-jump"
        atTop.lifetime = .keepAlways
        add(atTop)
        XCTAssertTrue(offered, "the top of the loaded history offers nothing to load more with\n\(app.debugDescription)")

        load.tap()
        let gone = NSPredicate(format: "exists == false OR hittable == false")
        let tapped = expectation(for: gone, evaluatedWith: load)
        wait(for: [tapped], timeout: 5)
        let reading = XCTAttachment(screenshot: app.screenshot())
        reading.name = "top-after-tap"
        reading.lifetime = .keepAlways
        add(reading)
    }
}
