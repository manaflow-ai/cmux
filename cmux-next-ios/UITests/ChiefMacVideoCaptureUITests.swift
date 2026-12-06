import XCTest

/// The pictures for Lawrence's 2026-12-05 ask ("like if the agent sends me a video") on the phone: Chief sends a
/// recording of the Mac's on a line of its own (`-cmux-mobile-chief-mac-video`, through the real ChiefWire, the
/// recording read as the link reads it). After: a video bubble with its first frame, a Play mark and its length;
/// a tap plays it in Quick Look. Before (`-cmux-mobile-chief-mac-video-before`, the recording not read, as every
/// phone did): the path as a link. A capture only: `ChiefLocalVideoTests` checks the rule and the mapping.
final class ChiefMacVideoCaptureUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(dark: Bool, before: Bool) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-chief-mac-video", "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        if before { app.launchArguments.append("-cmux-mobile-chief-mac-video-before") }
        app.launch()
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        XCTAssertTrue(app.cells["conversation.message.msg_local_10"].waitForExistence(timeout: 30),
                      "Chief's recording message\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func keep(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testCaptureTheRecordingBefore() throws {
        for dark in [false, true] {
            let app = launch(dark: dark, before: true)
            keep(app, dark ? "chief-mac-video-before-dark" : "chief-mac-video-before-light")
            app.terminate()
        }
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testCaptureTheRecordingAfterAndPlayIt() throws {
        for dark in [false, true] {
            let app = launch(dark: dark, before: false)
            // The message's cell reads its parts as one label: the video bubble says its name and length.
            let cell = app.cells.matching(NSPredicate(format: "label CONTAINS 'Attachment, sidebar-fix.mp4, 0:03'")).firstMatch
            XCTAssertTrue(cell.waitForExistence(timeout: 30), "the video bubble\n\(app.debugDescription)")
            keep(app, dark ? "chief-mac-video-after-dark" : "chief-mac-video-after-light")
            if !dark {
                // The bubble is the cell's upper part, on the leading side (the text follows it).
                cell.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.3)).tap()
                // Quick Look's own close control shows once the preview is up.
                let done = app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Close'}")).firstMatch
                XCTAssertTrue(done.waitForExistence(timeout: 20), "Quick Look\n\(app.debugDescription)")
                keep(app, "chief-mac-video-playing-light")
            }
            app.terminate()
        }
        XCUIDevice.shared.appearance = .light
    }
}
