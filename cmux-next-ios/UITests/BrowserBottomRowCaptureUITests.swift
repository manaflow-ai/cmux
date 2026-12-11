import XCTest

/// I30 gallery: a browser tab's bottom row with the horizontal tabs (`[‹ ›] [address] [⌨]`),
/// with the keyboard down, rising, up and going, in light and dark. The page is
/// `-cmux-mobile-browser-events keyboard`: a synthetic Mac page with history that focuses a
/// field 2 s after it shows (the keyboard rises) and blurs it 3 s later (it goes), over and
/// over. Captures only, a frame every quarter second; BrowserKeyboardResizeUITests asserts the
/// layout and the width.
final class BrowserBottomRowCaptureUITests: XCTestCase {
    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testRowLight() {
        capture(.light)
    }

    @MainActor
    func testRowDark() {
        capture(.dark)
    }

    @MainActor
    private func capture(_ appearance: XCUIDevice.Appearance) {
        XCUIDevice.shared.appearance = appearance
        let mode = appearance == .dark ? "dark" : "light"
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-events", "keyboard", "-cmuxMobile.settings.horizontalTabs", "YES",
                                "-devswitch.browser.keybar", "groups"]
        // The app's own appearance setting: the simulator does not follow `XCUIDevice.appearance` on macOS 27 hosts.
        app.launchArguments += ["-cmuxMobile.settings.appearance", XCUIDevice.shared.appearance == .dark ? "dark" : "light"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["browser.stream"].waitForExistence(timeout: 20),
                      "browser page\n\(app.debugDescription)")
        // Down, the field focuses (up), blurs (down), focuses again: a cycle and a half.
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 9 {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = String(format: "row-%@-%03d-%04.1fs", mode, index, Date().timeIntervalSince(start))
            attachment.lifetime = .keepAlways
            add(attachment)
            index += 1
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: 0.25)
        }
        app.terminate()
    }
}
