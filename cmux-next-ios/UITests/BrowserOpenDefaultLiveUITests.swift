import XCTest

/// T118: Settings → Browser → Open New Pages takes effect for every browser tab, the ones
/// already open too, live when it changes (`BrowserOpenDefaultLiveDemoRoot`). Tabs by three paths:
/// a Mac tab open before this iPhone first listed the Mac, a Mac tab restored under a new surface
/// id after the Mac restarted, and a terminal's Open Link. Before the fix the first two stayed
/// streamed under every choice and the terminal's tab streamed always; no tab moved when the
/// choice changed.
final class BrowserOpenDefaultLiveUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor
    func testChangingTheSettingMovesEveryTab() {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-open-default-live"]
        app.launchEnvironment["CMUX_MOBILE_DEMO_OPEN_DEFAULT"] = "stream"
        app.launch()
        XCTAssertTrue(row(app, "Synced").waitForExistence(timeout: 20), "the demo\n\(app.debugDescription)")

        // Always Stream: everything streams, the terminal's link too.
        expect(app, ["Synced": "stream", "Restored": "stream"], "stream")
        app.buttons["openDefault.live.terminalLink"].tap()
        XCTAssertTrue(row(app, "github.com").waitForExistence(timeout: 10), "the terminal's link opened a tab")
        expect(app, ["Synced": "stream", "Restored": "stream", "github.com": "stream"], "stream")
        attach(app, "1-always-stream")

        // Always on iPhone: every open tab moves to the phone, with no new list from the Mac.
        app.buttons["openDefault.live.choice.phone"].tap()
        expect(app, ["Synced": "phone", "Restored": "phone", "github.com": "phone"], "phone")
        attach(app, "2-always-on-iphone")

        // Automatic: public pages on the phone, a signed-in site (github.com) streams.
        app.buttons["openDefault.live.choice.automatic"].tap()
        expect(app, ["Synced": "phone", "Restored": "phone", "github.com": "stream"], "automatic")
        attach(app, "3-automatic")

        // Back to Always Stream: every tab streams again.
        app.buttons["openDefault.live.choice.stream"].tap()
        expect(app, ["Synced": "stream", "Restored": "stream", "github.com": "stream"], "stream again")
        attach(app, "4-always-stream-again")
    }

    @MainActor private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any)["openDefault.live.tab.\(title)"]
    }

    @MainActor private func expect(_ app: XCUIApplication, _ targets: [String: String], _ step: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        for (title, target) in targets.sorted(by: { $0.key < $1.key }) {
            let element = row(app, title)
            let matched = NSPredicate(format: "value == %@", target)
            let wait = XCTNSPredicateExpectation(predicate: matched, object: element)
            let result = XCTWaiter.wait(for: [wait], timeout: 10)
            XCTAssertEqual(result, .completed, "\(step): \(title) should be \(target), is \(String(describing: element.value))",
                           file: file, line: line)
        }
        pause(1.5)
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
